{
  description = "Cloud Hypervisor Development with Custom Kernel and Ubuntu Rootfs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.05";
    rust-overlay.url = "github:oxalica/rust-overlay";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = {
    self,
    nixpkgs,
    rust-overlay,
    flake-utils,
    ...
  }:
    flake-utils.lib.eachDefaultSystem (
      system: let
        overlays = [(import rust-overlay)];
        pkgs = import nixpkgs {
          inherit system overlays;
        };
        rust-bin-custom = pkgs.rust-bin.stable."1.88.0".default.override {
          extensions = ["rust-src" "rust-analyzer"];
        };

        # Small custom kernel (built from upstream nixpkgs kernel) with minimal drivers built-in
        customKernel = pkgs.linux_6_6.override {
          structuredExtraConfig = with pkgs.lib.kernel; {
            # Virtio drivers built-in
            VIRTIO = yes;
            VIRTIO_PCI = yes;
            VIRTIO_BLK = yes;
            VIRTIO_NET = yes;
            VIRTIO_CONSOLE = yes;

            # Hypervisor/cpw support
            HYPERVISOR_GUEST = yes;
            PARAVIRT = yes;
            PARAVIRT_SPINLOCKS = yes;

            # Filesystem and console
            EXT4_FS = yes;
            SERIAL_8250 = yes;
            SERIAL_8250_CONSOLE = yes;

            # Force-disable bulky subsystems
            SOUND = pkgs.lib.mkForce no;
            DRM = pkgs.lib.mkForce no;
            FB = pkgs.lib.mkForce no;
            USB = pkgs.lib.mkForce no;
            WLAN = pkgs.lib.mkForce no;
            WIRELESS = pkgs.lib.mkForce no;
            BLUETOOTH = pkgs.lib.mkForce no;
          };
        };

        # Kernel packages for the custom kernel
        customKernelPackages = pkgs.linuxPackagesFor customKernel;

        # Create a minimal Alpine-based real ext4 raw disk image (real block device)
        alpineImage = pkgs.runCommand "alpine-rootfs" {
          nativeBuildInputs = with pkgs; [ wget gnutar ];
          buildInputs = [ pkgs.e2fsprogs ];
        } ''
          set -e
          mkdir -p rootfs

          # Download a recent Alpine minirootfs (x86_64)
          wget -O alpine-minirootfs.tar.gz \
            https://dl-cdn.alpinelinux.org/alpine/v3.19/releases/x86_64/alpine-minirootfs-3.19.6-x86_64.tar.gz

          tar -xzf alpine-minirootfs.tar.gz -C rootfs

          # Add a simple root user and copy test.py into /root if present
          mkdir -p rootfs/root
          if [ -f "${./test.py}" ]; then
            cp ${./test.py} rootfs/root/test.py || true
            chmod +x rootfs/root/test.py || true
          fi

          # Minimal passwd (static) so you can login if you install ssh later
          cat > rootfs/etc/passwd <<'EOF'
          root:x:0:0:root:/root:/bin/sh
          EOF

          # Create a 512M raw ext4 image containing the rootfs
          mkdir -p $out
          ${pkgs.e2fsprogs}/bin/mke2fs -t ext4 -d rootfs -r 1 -N 0 -m 1 -L "alpine-root" $out/alpine-rootfs.raw 512M
        '';

        # VM runner script using the custom kernel and the real raw disk image
        runVM = pkgs.writeShellScriptBin "run-ch-vm" ''
          #!/usr/bin/env bash
          set -e

          echo "=== Cloud Hypervisor VM (custom kernel + alpine raw disk) ==="
          echo "Kernel: ${customKernel}/bzImage"
          echo "Disk: ${alpineImage}/alpine-rootfs.raw"
          echo ""

          # Build cloud-hypervisor if not present
          if [ ! -f ./target/release/cloud-hypervisor ]; then
            echo "Building cloud-hypervisor..."
            cargo build --release
          fi

          sudo setcap cap_net_admin+ep ./target/release/cloud-hypervisor || true

          WORK_DIR="./vm-artifacts"
          mkdir -p "$WORK_DIR"

          if [ ! -f "$WORK_DIR/alpine.raw" ]; then
            echo "Copying raw disk image..."
            cp ${alpineImage}/alpine-rootfs.raw "$WORK_DIR/alpine.raw"
            chmod 644 "$WORK_DIR/alpine.raw"
          fi

          if [ ! -f "$WORK_DIR/bzImage" ]; then
            echo "Copying kernel bzImage..."
            cp ${customKernel}/bzImage "$WORK_DIR/bzImage"
            chmod 644 "$WORK_DIR/bzImage"
          fi

          echo "Starting VM..."
          echo "Login: root (use console or install ssh in the image)"
          echo ""

          ./target/release/cloud-hypervisor \
            --kernel $WORK_DIR/bzImage \
            --disk path="$WORK_DIR/alpine.raw" \
            --cmdline "console=ttyS0 root=/dev/vda rw" \
            --serial tty \
            --console off \
            --cpus boot=2 \
            --memory size=512M \
            --net "tap=,mac=,ip=,mask=" \
            "$@"
        '';

        # Script to run test inside VM via SSH (if networking is set up)
        testRunner = pkgs.writeShellScriptBin "test-vm" ''
          #!/usr/bin/env bash
          echo "This script would SSH into the VM and run the test"
          echo "First start the VM with: nix run .#vm"
          echo "Then find the VM's IP and run: ssh cloud@<VM_IP>"
          echo "Password: cloud"
          echo "Then run: python3 test.py"
        '';

   in {
        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            pkg-config
            openssl
            rust-bin-custom
            openssh
          ];

          shellHook = ''
            echo "=== Cloud Hypervisor Development ==="
            echo "Available commands:"
            echo "  nix build .#kernel        - Build Cloud Hypervisor kernel"
            echo "  nix build .#ubuntu-image  - Build Ubuntu cloud image"
            echo "  nix run .#vm              - Run VM with custom kernel + Ubuntu"
            echo ""
            echo "VM will start with:"
            echo "  - Custom Cloud Hypervisor kernel (ch-6.12.8)"
            echo "  - Ubuntu 22.04 cloud image"
            echo "  - Your test.py script included"
            echo "  - Login: cloud/cloud"
            echo ""
          '';
        };

        packages = {
          kernel = customKernel;
          "alpine-image" = alpineImage;
          vm-runner = runVM;
          test-runner = testRunner;
          default = runVM;
        };

        apps = {
          vm = {
            type = "app";
            program = "${runVM}/bin/run-ch-vm";
          };
          default = {
            type = "app";
            program = "${runVM}/bin/run-ch-vm";
          };
        };
      }
    );
}
