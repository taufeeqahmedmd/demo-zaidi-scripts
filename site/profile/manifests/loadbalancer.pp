# @summary HAProxy with a backend pool built from exported resources.
#
# @param frontend_port Port clients connect to.
# @param backend_name Backend pool name. Must match the web profile.
# @param balance Balancing algorithm.
class profile::loadbalancer (
  Stdlib::Port $frontend_port = 80,
  String[1] $backend_name = 'bk_web',
  Enum['roundrobin', 'leastconn', 'source'] $balance = 'roundrobin',
) {
  $pool_tag = "fincore_lb_${server_facts['environment']}"

  class { 'haproxy':
    global_options => { 'nbthread' => $facts['processors']['count'] },
    merge_options  => true,
  }

  haproxy::frontend { 'fe_web':
    mode             => 'http',
    bind             => { "0.0.0.0:${frontend_port}" => [] },
    options          => { 'default_backend' => $backend_name },
    collect_exported => false,
  }

  haproxy::backend { $backend_name:
    mode             => 'http',
    collect_exported => false,
    options          => {
      'balance' => $balance,
      'option'  => ['httpchk GET /healthz'],
    },
  }

  # Only web nodes from this environment join the pool.
  Haproxy::Balancermember <<| listening_service == $backend_name and tag == $pool_tag |>>
}
