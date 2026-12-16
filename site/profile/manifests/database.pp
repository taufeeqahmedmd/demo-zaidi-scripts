# @summary PostgreSQL server with an application database and nightly backup.
#
# @param db_password Application user password (eyaml).
# @param postgres_password Superuser password (eyaml).
# @param pg_version PostgreSQL major version (per OS).
# @param db_name Application database.
# @param db_user Application database user.
# @param app_network Network allowed to connect.
# @param backup_dir Where dumps are written.
# @param backup_hour Hour of the nightly backup (UTC).
# @param backup_minute Minute of the nightly backup.
# @param retention_days Days to keep dumps.
class profile::database (
  Sensitive[String[1]] $db_password,
  Sensitive[String[1]] $postgres_password,
  String[1] $pg_version,
  String[1] $db_name = 'fincore',
  String[1] $db_user = 'fincore_app',
  Stdlib::IP::Address::V4::CIDR $app_network = '10.0.0.0/8',
  Stdlib::Absolutepath $backup_dir = '/srv/pg_backups',
  Integer[0, 23] $backup_hour = 2,
  Integer[0, 59] $backup_minute = 0,
  Integer[1] $retention_days = 7,
) {
  $use_dnf_module = $facts['os']['family'] == 'RedHat'
  $cron_package = $facts['os']['family'] ? {
    'RedHat' => 'cronie',
    default  => 'cron',
  }

  class { 'postgresql::globals':
    version           => $pg_version,
    manage_dnf_module => $use_dnf_module,
  }
  -> class { 'postgresql::server':
    listen_addresses    => ['localhost', $facts['networking']['ip']],
    postgres_password   => $postgres_password,
    password_encryption => 'scram-sha-256',
  }

  postgresql::server::config_entry { 'max_parallel_workers':
    value => $facts['processors']['count'],
  }

  # The salt defaults to the user name, so the hash is the same on every run.
  postgresql::server::db { $db_name:
    user     => $db_user,
    password => postgresql::postgresql_password($db_user, $db_password, true, 'scram-sha-256'),
    encoding => 'UTF8',
  }

  postgresql::server::pg_hba_rule { 'allow application network':
    type        => 'host',
    database    => $db_name,
    user        => $db_user,
    address     => $app_network,
    auth_method => 'scram-sha-256',
  }

  file { $backup_dir:
    ensure  => directory,
    owner   => 'postgres',
    group   => 'postgres',
    mode    => '0700',
    require => Class['postgresql::server'],
  }

  file { '/usr/local/sbin/fincore_pg_backup.sh':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    content => epp('profile/pg_backup.sh.epp', {
      'backup_dir'     => $backup_dir,
      'retention_days' => $retention_days,
    }),
  }

  exec { 'initial database backup':
    command  => "/usr/local/sbin/fincore_pg_backup.sh && /bin/touch ${backup_dir}/.initial_done",
    creates  => "${backup_dir}/.initial_done",
    user     => 'postgres',
    cwd      => $backup_dir,
    provider => 'shell',
    require  => [
      File[$backup_dir],
      File['/usr/local/sbin/fincore_pg_backup.sh'],
      Postgresql::Server::Db[$db_name],
    ],
  }

  package { $cron_package:
    ensure => installed,
  }

  cron { 'fincore postgres backup':
    ensure  => present,
    command => '/usr/local/sbin/fincore_pg_backup.sh',
    user    => 'postgres',
    hour    => $backup_hour,
    minute  => $backup_minute,
    require => [Package[$cron_package], File['/usr/local/sbin/fincore_pg_backup.sh']],
  }
}
