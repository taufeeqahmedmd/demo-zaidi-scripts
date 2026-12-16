# @summary Primary server: its services, r10k configuration and monitoring target list.
#
# @param r10k_remote Git repository that r10k deploys from. The default is the
#   internal repository that holds this code plus the encrypted secrets.
class profile::puppet_primary (
  String[1] $r10k_remote = '/var/lib/fincore/control-repo.git',
) {
  include profile::base

  $target_dir = $profile::base::monitoring_target_dir

  $r10k_config = @("YAML")
    ---
    cachedir: /opt/puppetlabs/puppet/cache/r10k
    sources:
      fincore:
        remote: ${r10k_remote}
        basedir: /etc/puppetlabs/code/environments
    | YAML

  service { ['postgresql', 'puppetdb', 'puppetserver']:
    ensure => running,
    enable => true,
  }

  file { '/etc/puppetlabs/r10k':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  file { '/etc/puppetlabs/r10k/r10k.yaml':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => $r10k_config,
  }

  file { $target_dir:
    ensure  => directory,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    recurse => true,
    purge   => true,
  }

  File <<| tag == 'fincore_monitoring' |>>
}
