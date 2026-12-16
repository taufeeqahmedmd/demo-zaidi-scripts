# @summary Web and application server.
class role::web_server {
  include profile::base
  include profile::webserver
}
