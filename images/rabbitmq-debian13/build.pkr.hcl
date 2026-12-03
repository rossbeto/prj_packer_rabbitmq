build {
  name    = "rabbitmq"
  sources = ["source.amazon-ebs.rabbitmq"]

  # Bake order (filled in by later phases):
  #   1. apt baseline + SSM agent (shell installers)          phase 003
  #   2. OS baseline + hardening (Ansible, devsec)              phase 003
  #   3. RabbitMQ installer                                     phase 004
  #   4. smoke test, security checks, audit + evidence          phase 006
  #   5. final cleanup -- ALWAYS the last provisioner           phase 006
  provisioner "shell" {
    inline_shebang = "/bin/bash -eux"
    inline         = ["echo 'skeleton: provisioners are added in phases 003-006'"]
  }

  # One manifest per bake under build/ (gitignored); CI uploads it. custom_data records what
  # the tags record, so the manifest alone answers "what is in this AMI?".
  post-processor "manifest" {
    output     = "../../build/packer-manifest.json"
    strip_path = true
    custom_data = {
      ami_name         = local.ami_name
      git_commit       = var.git_commit
      base_ami_id      = var.base_ami_id
      rabbitmq_version = var.rabbitmq_version
      erlang_version   = var.erlang_version
    }
  }
}
