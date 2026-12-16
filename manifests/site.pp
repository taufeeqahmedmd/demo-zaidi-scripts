# Exactly one role per node.

node 'puppet.fincore.internal' {
  include role::puppet_primary
}

node default {
  $node_role = $trusted['extensions']['pp_role']

  case $node_role {
    'web_server', 'db_server', 'load_balancer': {
      include "role::${node_role}"
    }
    default: {
      fail("${trusted['certname']} has no valid pp_role certificate extension")
    }
  }
}
