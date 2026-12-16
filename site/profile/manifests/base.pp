# @summary Baseline for every node: time, SSH hardening, firewall, users, MOTD.
#
# @param ntp_servers Time servers (Hiera merge: first).
# @param admin_users Administrator accounts (Hiera merge: unique).
# @param firewall_rules Extra accept rules (Hiera merge: deep).
# @param admin_ssh_keys Public ed25519 key body for each administrator.
# @param ssh_port SSH listening port.
# @param ssh_permit_root_login Whether root may log in over SSH.
# @param ssh_password_authentication Whether password logins are allowed.
# @param ssh_max_auth_tries Failed attempts allowed per connection.
# @param ssh_allow_groups Limit SSH to these groups. Empty means no limit.
# @param monitoring_api_key Key used by the monitoring client.
# @param monitoring_target_dir Directory on the primary for monitoring targets.
class profile::base (
  Array[Stdlib::Host, 1] $ntp_servers,
  Array[String[1]] $admin_users,
  Hash[String[1], Hash] $firewall_rules = {},
  Hash[String[1], String[1]] $admin_ssh_keys = {},
  Stdlib::Port $ssh_port = 22,
  Boolean $ssh_permit_root_login = false,
  Boolean $ssh_password_authentication = false,
  Integer[1] $ssh_max_auth_tries = 3,
  Array[String[1]] $ssh_allow_groups = [],
  Optional[Sensitive[String[1]]] $monitoring_api_key = undef,
  Stdlib::Absolutepath $monitoring_target_dir = '/etc/fincore/monitoring-targets',
) {
  $environment_name = $server_facts['environment']
  $node_role = $trusted['extensions']['pp_role'] ? {
    undef   => 'puppet_primary',
    default => $trusted['extensions']['pp_role'],
  }

  case $facts['os']['family'] {
    'RedHat': {
      $ssh_service       = 'sshd'
      $chrony_service    = 'chronyd'
      $chrony_conf       = '/etc/chrony.conf'
      $admin_group       = 'wheel'
      $firewall_services = ['nftables', 'iptables']
    }
    'Debian': {
      $ssh_service       = 'ssh'
      $chrony_service    = 'chrony'
      $chrony_conf       = '/etc/chrony/chrony.conf'
      $admin_group       = 'sudo'
      $firewall_services = ['netfilter-persistent']
    }
    default: {
      fail("profile::base does not support OS family ${facts['os']['family']}")
    }
  }

  if $environment_name == 'production' {
    $banner        = 'PRODUCTION system. Authorised use only. All changes go through Git.'
    $ssh_log_level = 'VERBOSE'
  } elsif $environment_name == 'staging' {
    $banner        = 'Staging system. Authorised use only.'
    $ssh_log_level = 'INFO'
  } else {
    $banner        = 'Development system. Authorised use only.'
    $ssh_log_level = 'INFO'
  }

  file { '/etc/fincore':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  # Check in every 30 minutes.
  ini_setting { 'puppet agent runinterval':
    ensure  => present,
    path    => '/etc/puppetlabs/puppet/puppet.conf',
    section => 'agent',
    setting => 'runinterval',
    value   => '30m',
  }

  service { 'puppet':
    ensure => running,
    enable => true,
  }

  exec { 'set timezone to UTC':
    command  => '/usr/bin/timedatectl set-timezone UTC',
    unless   => "/usr/bin/timedatectl show -p Timezone --value | /bin/grep -qxE '(Etc/)?UTC'",
    provider => 'shell',
  }

  # Time synchronisation (package, file, service)
  package { 'chrony':
    ensure => installed,
  }

  file { $chrony_conf:
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => epp('profile/chrony.conf.epp', { 'servers' => $ntp_servers }),
    require => Package['chrony'],
  }

  service { $chrony_service:
    ensure    => running,
    enable    => true,
    subscribe => File[$chrony_conf],
  }

  # Administrator accounts
  group { 'fincore-admins':
    ensure => present,
    before => User[$admin_users],
  }

  $admin_users.each |String $user_name| {
    user { $user_name:
      ensure     => present,
      groups     => ['fincore-admins', $admin_group],
      shell      => '/bin/bash',
      managehome => true,
    }

    if $admin_ssh_keys[$user_name] {
      ssh_authorized_key { "${user_name}@fincore":
        ensure => present,
        user   => $user_name,
        type   => 'ssh-ed25519',
        key    => $admin_ssh_keys[$user_name],
      }
    }
  }

  # SSH hardening
  package { 'openssh-server':
    ensure => installed,
  }

  file { '/etc/ssh/sshd_config':
    ensure       => file,
    owner        => 'root',
    group        => 'root',
    mode         => '0600',
    content      => epp('profile/sshd_config.epp', {
      'port'                    => $ssh_port,
      'permit_root_login'       => $ssh_permit_root_login,
      'password_authentication' => $ssh_password_authentication,
      'max_auth_tries'          => $ssh_max_auth_tries,
      'log_level'               => $ssh_log_level,
      'allow_groups'            => $ssh_allow_groups,
    }),
    validate_cmd => '/usr/sbin/sshd -t -f %',
    require      => Package['openssh-server'],
    notify       => Service[$ssh_service],
  }

  service { $ssh_service:
    ensure => running,
    enable => true,
  }

  # Firewall baseline: accept what is listed, drop everything else
  include firewall

  # Add rules only once the persistence service is up: starting it reloads the saved rules.
  Service[$firewall_services] -> Firewall <| |>

  if $facts['os']['family'] == 'RedHat' {
    # The packaged rule file ends in REJECT and would be loaded after the purge
    # has already run. Empty it before the service first reads it.
    exec { 'clear stock iptables rules':
      command  => "printf '*filter\\nCOMMIT\\n' > /etc/sysconfig/iptables",
      onlyif   => "grep -q 'icmp-host-prohibited' /etc/sysconfig/iptables",
      path     => ['/usr/bin', '/bin'],
      provider => 'shell',
      require  => Package['iptables-nft-services'],
      before   => Service['iptables'],
    }
  }

  firewallchain { 'INPUT:filter:IPv4':
    ensure => present,
    purge  => true,
  }

  $baseline_rules = {
    '000 accept established' => { 'proto' => 'all', 'ctstate' => ['RELATED', 'ESTABLISHED'] },
    '001 accept loopback'    => { 'proto' => 'all', 'iniface' => 'lo' },
    '002 accept icmp'        => { 'proto' => 'icmp' },
    '010 accept ssh'         => { 'dport' => $ssh_port },
  }
  $all_rules = $baseline_rules + $firewall_rules

  $all_rules.each |String $rule_name, Hash $rule| {
    firewall { $rule_name:
      *   => { 'proto' => 'tcp', 'jump' => 'accept' } + $rule,
      tag => 'fincore_accept',
    }
  }

  firewall { '999 drop all other input':
    proto => 'all',
    jump  => 'drop',
  }

  Firewall <| tag == 'fincore_accept' |>
  -> Firewall['999 drop all other input']

  # Message of the day. Only stable values, so a second run changes nothing.
  file { '/etc/motd':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => epp('profile/motd.epp', {
      'banner'           => $banner,
      'fqdn'             => $facts['networking']['fqdn'],
      'ip'               => $facts['networking']['ip'],
      'os'               => "${facts['os']['name']} ${facts['os']['release']['full']}",
      'role'             => $node_role,
      'environment_name' => $environment_name,
      'processors'       => $facts['processors']['count'],
      'admin_users'      => $admin_users,
    }),
  }

  # Monitoring registration
  if $monitoring_api_key {
    file { '/etc/fincore/monitoring.key':
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
      content => $monitoring_api_key,
    }
  }

  @@file { "monitoring target ${trusted['certname']}":
    ensure  => file,
    path    => "${monitoring_target_dir}/${trusted['certname']}.json",
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => stdlib::to_json({
      'certname'    => $trusted['certname'],
      'ip'          => $facts['networking']['ip'],
      'role'        => $node_role,
      'environment' => $environment_name,
    }),
    tag     => 'fincore_monitoring',
  }
}
