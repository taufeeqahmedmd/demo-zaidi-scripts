# @summary Puppet primary server.
class role::puppet_primary {
  include profile::base
  include profile::puppet_primary
}
