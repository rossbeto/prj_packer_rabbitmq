build {
  name    = "rabbitmq"
  sources = ["source.amazon-ebs.rabbitmq"]

  # Bake order:
  #   1. apt baseline + SSM agent (shell installers)          phase 003
  #   2. OS baseline + hardening (Ansible, devsec)              phase 003
  #   3. RabbitMQ installer                                     phase 004
  #   4. smoke test, security checks, audit + evidence          phase 006
  #   5. final cleanup -- ALWAYS the last provisioner           phase 006

  # ── 1. Pre-Ansible installers ──────────────────────────────────────────────
  provisioner "shell" {
    inline_shebang = "/bin/bash -eux"
    inline         = ["mkdir -p ${local.remote_installers_dir}/lib"]
  }

  provisioner "file" {
    source      = "${path.root}/../../installers/lib/"
    destination = "${local.remote_installers_dir}/lib"
  }

  dynamic "provisioner" {
    for_each = local.pre_ansible_installers
    labels   = ["shell"]
    content {
      inline_shebang = "/bin/bash -eux"
      inline         = ["mkdir -p ${local.remote_installers_dir}/${provisioner.key}"]
    }
  }

  dynamic "provisioner" {
    for_each = local.pre_ansible_installers
    labels   = ["file"]
    content {
      source      = "${path.root}/../../installers/${provisioner.key}/"
      destination = "${local.remote_installers_dir}/${provisioner.key}"
    }
  }

  dynamic "provisioner" {
    for_each = local.pre_ansible_installers
    labels   = ["shell"]
    content {
      inline_shebang = "/bin/bash -eux"
      inline = [
        "cd ${local.remote_installers_dir}/${provisioner.key}",
        "chmod +x ./install ../lib/*.sh",
        "sudo ./install ${provisioner.value.install_options}",
        "cd /",
        "sudo rm -rf ${local.remote_installers_dir}/${provisioner.key}",
      ]
    }
  }

  # ── 2. OS baseline + hardening ─────────────────────────────────────────────
  provisioner "ansible" {
    command          = "${path.root}/../../tools/ansible-playbook"
    playbook_file    = "${path.root}/../../ansible/playbook.yml"
    user             = var.ssh_username
    ansible_env_vars = ["ANSIBLE_CONFIG=${path.root}/../../ansible/ansible.cfg", "ANSIBLE_NOCOLOR=1"]
    extra_arguments  = ["--extra-vars", jsonencode(local.ansible_vars)]
    timeout          = "30m"

    # Explicit, not the plugin default: Ansible reaches the builder THROUGH Packer's existing
    # SSH connection. D-12 relies on it: once ssh_hardening's Match rules deny this host's
    # address, only that already-open connection still works (verify, U-V01).
    use_proxy = true
    # (verify, U-V16) The proxy adapter's host key and client key are RSA; OpenSSH >= 8.8
    # refuses ssh-rsa by default. Allowed for this loopback hop only.
    ansible_ssh_extra_args = ["-o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedKeyTypes=+ssh-rsa"]
  }

  # Ansible leaves its remote temp tree in the build user's home
  # (https://github.com/hashicorp/packer-plugin-ansible/issues/18).
  provisioner "shell" {
    inline_shebang = "/bin/bash -eux"
    inline         = ["sudo rm -rf /home/${var.ssh_username}/.ansible"]
  }

  # ── 3. RabbitMQ layer (after the hardening, so it is proven on the hardened OS) ──
  provisioner "shell" {
    inline_shebang = "/bin/bash -eux"
    inline         = ["mkdir -p ${local.remote_installers_dir}/rabbitmq"]
  }

  provisioner "file" {
    source      = "${path.root}/../../installers/rabbitmq/"
    destination = "${local.remote_installers_dir}/rabbitmq"
  }

  provisioner "shell" {
    inline_shebang = "/bin/bash -eux"
    # sudo resets the environment: pass the pins explicitly through env.
    inline = [
      "cd ${local.remote_installers_dir}/rabbitmq",
      "chmod +x ./install ./files/*.sh",
      "sudo env RABBITMQ_VERSION='${var.rabbitmq_version}' ERLANG_VERSION='${var.erlang_version}' ./install",
      "cd /",
      "sudo rm -rf ${local.remote_installers_dir}",
    ]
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
