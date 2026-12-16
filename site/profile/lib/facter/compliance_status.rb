# frozen_string_literal: true

# Deployment tier and compliance posture of a FinCore node.
Facter.add(:compliance_status) do
  confine kernel: 'Linux'

  setcode do
    sshd_lines = File.readable?('/etc/ssh/sshd_config') ? File.readlines('/etc/ssh/sshd_config') : []

    # sshd uses the first value it reads for a keyword.
    sshd_value = lambda do |keyword|
      line = sshd_lines.find { |entry| entry.match?(%r{\A\s*#{keyword}\s+}i) }
      line&.split&.fetch(1, nil)&.downcase
    end

    active = lambda do |unit|
      Facter::Core::Execution.execute("systemctl is-active #{unit}", on_fail: '').strip == 'active'
    end

    rules = Facter::Core::Execution.execute('iptables -S INPUT', on_fail: '')

    checks = {
      'ssh_root_login_disabled' => sshd_value.call('PermitRootLogin') == 'no',
      'ssh_password_auth_disabled' => sshd_value.call('PasswordAuthentication') == 'no',
      'time_sync_active' => active.call('chronyd') || active.call('chrony'),
      'firewall_default_drop' => rules.include?('999 drop all other input'),
    }

    deployment = Facter.value(:fincore_deployment) || {}

    checks.merge('tier' => deployment['tier'] || 'unknown', 'compliant' => checks.values.all?)
  end
end
