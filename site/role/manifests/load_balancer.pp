# @summary Load balancer.
class role::load_balancer {
  include profile::base
  include profile::loadbalancer
}
