# @summary One Nginx virtual host. Declare as many as needed on a node.
#
# @param server_name DNS name this virtual host answers to.
# @param port Port to listen on.
# @param php Whether to pass PHP requests to PHP-FPM.
# @param php_socket PHP-FPM socket path.
define profile::webserver::vhost (
  Stdlib::Fqdn $server_name,
  Stdlib::Port $port = 80,
  Boolean $php = true,
  Stdlib::Absolutepath $php_socket = '/run/php/php8.1-fpm.sock',
) {
  $docroot = "/var/www/${title}"
  $index_file = $php ? {
    true    => 'index.php',
    default => 'index.html',
  }
  $index_body = $php ? {
    true    => "<?php echo '${title} served by ' . gethostname(); ?>\n",
    default => "${title}\n",
  }

  file { $docroot:
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  # Placeholder page. Created once so application deployments are not overwritten.
  file { "${docroot}/${index_file}":
    ensure  => file,
    mode    => '0644',
    content => $index_body,
    replace => false,
  }

  file { "/etc/nginx/conf.d/${title}.conf":
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => epp('profile/vhost.conf.epp', {
      'server_name' => $server_name,
      'port'        => $port,
      'docroot'     => $docroot,
      'index_file'  => $index_file,
      'php'         => $php,
      'php_socket'  => $php_socket,
    }),
    require => [Package['nginx'], File[$docroot]],
    notify  => Service['nginx'],
  }
}
