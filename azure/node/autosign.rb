#!/opt/puppetlabs/puppet/bin/ruby
# frozen_string_literal: true

# Policy autosigning. A request is signed only while a deployment is in progress and only if
#   * it carries the one-time token of that deployment,
#   * its name follows the FinCore naming pattern, and
#   * the role it asks for matches that name (a web node cannot ask for database secrets).
# Puppet passes the certname as the argument and the CSR on standard input.
require 'openssl'

TOKEN_FILE = ENV.fetch('FINCORE_TOKEN_FILE', '/etc/puppetlabs/puppet/autosign.token')
ROLES = { 'web' => 'web_server', 'lb' => 'load_balancer', 'db' => 'db_server' }.freeze
PP_ROLE_OID = '1.3.6.1.4.1.34380.1.1.13'

def refuse(reason)
  warn "autosign refused: #{reason}"
  exit 1
end

certname = ARGV[0].to_s
match = certname.match(/\A(web|lb|db)\d{2}\.fincore\.internal\z/)
refuse('name does not match the naming pattern') unless match
refuse('no deployment in progress') unless File.readable?(TOKEN_FILE)
token = File.read(TOKEN_FILE).strip
refuse('empty token file') if token.empty?

csr = OpenSSL::X509::Request.new($stdin.read)
refuse('bad signature on request') unless csr.verify(csr.public_key)

attributes = csr.attributes.map { |attribute| [attribute.oid, attribute.value] }.to_h
password = attributes['challengePassword']
refuse('wrong or missing token') unless password && password.value.first.value == token

extensions = attributes['extReq']
refuse('no extensions requested') unless extensions
role = extensions.value.first.value.find { |ext| ext.value.first.oid == PP_ROLE_OID }
refuse('no pp_role requested') unless role
requested = OpenSSL::ASN1.decode(role.value.last.value).value
refuse("role #{requested} does not fit #{certname}") unless requested == ROLES[match[1]]
