terraform {
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "0.8.3"
    }
  }
}

provider "libvirt" {
  uri = "qemu:///system"
}

locals {
  vms = ["generator", "processing", "bigdata", "monitoring"]

  # MAC fixo: o netplan gerado pelo cloud-init no primeiro boot fica amarrado ao MAC.
  # Se a VM for recriada (ex.: mudança de memória) com outro MAC, ela fica sem rede.
  # cpu_mode "host-passthrough" expõe a CPU real; o modelo padrão (qemu64) não tem
  # as instruções x86-64-v2 exigidas pelo NumPy/pandas atuais.
  vm_config = {
    generator  = { memory = 1024, vcpu = 1, mac = "52:54:00:52:D9:1D", cpu_mode = "custom" }
    processing = { memory = 2048, vcpu = 2, mac = "52:54:00:D2:7B:B6", cpu_mode = "custom" }
    bigdata    = { memory = 3072, vcpu = 2, mac = "52:54:00:6E:F5:69", cpu_mode = "host-passthrough" }
    monitoring = { memory = 2048, vcpu = 2, mac = "52:54:00:FA:0B:29", cpu_mode = "custom" }
  }

  # file() só roda se a chave existir; senão o plan falha na precondition, com mensagem clara.
  ssh_pub_key_path = pathexpand("~/.ssh/devops_lab.pub")
  ssh_pub_key      = fileexists(local.ssh_pub_key_path) ? trimspace(file(local.ssh_pub_key_path)) : ""
}

resource "libvirt_volume" "ubuntu_base" {
  name   = "ubuntu-24.04-base.qcow2"
  pool   = "default"
  source = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
  format = "qcow2"

  # A URL "current" muda de conteúdo. Ignorar source evita recriar a base e os
  # discos das VMs num apply seguinte.
  lifecycle {
    ignore_changes = [source]
  }
}

resource "libvirt_volume" "vm_disk" {
  count = length(local.vms)

  name           = "${local.vms[count.index]}.qcow2"
  pool           = "default"
  base_volume_id = libvirt_volume.ubuntu_base.id
  format         = "qcow2"
  size           = 10737418240
}

resource "libvirt_cloudinit_disk" "init" {
  count = length(local.vms)

  name = "${local.vms[count.index]}-cloudinit.iso"
  pool = "default"

  user_data = templatefile("${path.module}/cloud_init.cfg", {
    hostname = local.vms[count.index]
    ssh_key  = local.ssh_pub_key
  })

  lifecycle {
    precondition {
      condition     = can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) ", local.ssh_pub_key))
      error_message = "Chave pública ausente ou inválida em ~/.ssh/devops_lab.pub. Gere com: ssh-keygen -t ed25519 -f ~/.ssh/devops_lab"
    }
  }
}

resource "libvirt_domain" "vm" {
  count = length(local.vms)

  name   = local.vms[count.index]
  # Sem autostart: as VMs só ligam quando iniciadas manualmente (virsh start ou setup.sh).
  autostart = false
  memory    = local.vm_config[local.vms[count.index]].memory
  vcpu   = local.vm_config[local.vms[count.index]].vcpu

  cloudinit = libvirt_cloudinit_disk.init[count.index].id

  network_interface {
    network_name   = "default"
    mac            = local.vm_config[local.vms[count.index]].mac
    wait_for_lease = true
  }

  disk {
    volume_id = libvirt_volume.vm_disk[count.index].id
  }

  cpu {
    mode = local.vm_config[local.vms[count.index]].cpu_mode
  }

  console {
    type        = "pty"
    target_type = "serial"
    target_port = "0"
  }
}

output "ips" {
  value = {
    for i, vm in libvirt_domain.vm : local.vms[i] => try(vm.network_interface[0].addresses[0], "pending")
  }
}
