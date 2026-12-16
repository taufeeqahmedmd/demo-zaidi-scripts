# @summary Nginx and PHP-FPM with any number of virtual hosts.
#
# @param nginx_user Account that runs Nginx (per OS).
# @param php_package PHP-FPM package name (per OS).
# @param php_service PHP-FPM service name (per OS).
# @param php_socket PHP-FPM socket path (per OS).
# @param vhosts Virtual hosts, keyed by application name.
# @param listen_port Port the load balancer connects to.
# @param lb_backend Name of the HAProxy backend to join.
class profile::webserver (
  String[1] $nginx_user,
  String[1] $php_package,
  String[1] $php_service,
  Stdlib::Absolutepath $php_socket,
  Hash[String[1], Hash] $vhosts = {},
  Stdlib::Port $listen_port = 80,
  String[1] $lb_backend = 'bk_web',
) {
  package { ['nginx', $php_package, 'python3']:
    ensure => installed,
  }

  file { '/etc/nginx/nginx.conf':
    ensure       => file,
    owner        => 'root',
    group        => 'root',
    mode         => '0644',
    content      => epp('profile/nginx.conf.epp', {
      'user'             => $nginx_user,
      'worker_processes' => $facts['processors']['count'],
    }),
    validate_cmd => '/usr/sbin/nginx -t -c %',
  }

  # Anything in conf.d that Puppet does not manage is removed.
  file { '/etc/nginx/conf.d':
    ensure  => directory,
    recurse => true,
    purge   => true,
    require => Package['nginx'],
    notify  => Service['nginx'],
  }

  file { '/var/www':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  service { $php_service:
    ensure  => running,
    enable  => true,
    require => Package[$php_package],
  }

  service { 'nginx':
    ensure => running,
    enable => true,
  }

  Package['nginx']
  -> File['/etc/nginx/nginx.conf']
  ~> Service['nginx']

  $vhosts.each |String $vhost_name, Hash $settings| {
    profile::webserver::vhost { $vhost_name:
      * => { 'php_socket' => $php_socket, 'port' => $listen_port } + $settings,
    }
  }

  $server_names = $vhosts.map |String $vhost_name, Hash $settings| {
    $settings['server_name']
  }

  $server_list = join($server_names, "\n")

  file { '/etc/fincore/vhosts.txt':
    ensure  => file,
    mode    => '0644',
    content => "${server_list}\n",
  }

  # Ask this environment's load balancers to add this node to the pool.
  @@haproxy::balancermember { "web ${trusted['certname']}":
    listening_service => $lb_backend,
    server_names      => $facts['networking']['hostname'],
    ipaddresses       => $facts['networking']['ip'],
    ports             => $listen_port,
    options           => 'check',
    tag               => "fincore_lb_${server_facts['environment']}",
  }
}
