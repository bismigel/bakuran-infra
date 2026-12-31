{ lib, pkgs, ... }:
let
  bootstrapKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILj/syjQTnLwTGNHC4IKec2QXJpzXOExBQKGJI6/p4Mz";
in
{
  imports = [ ./disko.nix ./vramsched.nix ];

  boot.initrd.availableKernelModules = [ "xhci_pci" "ehci_pci" "nvme" "usbhid" "usb_storage" "sd_mod" ];
  boot.kernelPackages = pkgs.linuxPackages_latest;
  boot.kernelModules = [ "kvm-intel" "amdgpu" ];
  boot.loader.systemd-boot = {
    enable = true;
    configurationLimit = 5;
  };
  boot.loader.efi.canTouchEfiVariables = true;
  hardware.cpu.intel.updateMicrocode = true;
  hardware.graphics.enable = true;
  hardware.enableRedistributableFirmware = true;

  networking.hostName = "saluyot-inference";
  # First address in the reserved AI-host range (.91–.94), outside the DHCP pool.
  networking.useDHCP = false;
  networking.interfaces.eno1.ipv4.addresses = [{ address = "192.168.10.91"; prefixLength = 24; }];
  networking.defaultGateway = { address = "192.168.10.1"; interface = "eno1"; };
  networking.nameservers = [ "192.168.10.1" ];
  networking.firewall.enable = true;

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };
  users.mutableUsers = false;
  users.users.root.openssh.authorizedKeys.keys = [ bootstrapKey ];
  users.users.nixos = {
    isNormalUser = true;
    extraGroups = [ "wheel" "video" "render" ];
    openssh.authorizedKeys.keys = [
      bootstrapKey
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPfWxvkd3Yfc8fi4AyLPZ/np1XgpoknCEE+JgbXp8syJ halaman@Kalachuchi-PC"
    ];
  };
  security.sudo.wheelNeedsPassword = false;

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    users.nixos = import ./home.nix;
  };

  # The models partition is local and independent of the OS / Nix store.
  systemd.tmpfiles.rules = [ "d /mnt/models 0750 nixos users -" ];
  services.fstrim.enable = true;
  zramSwap = {
    enable = true;
    memoryPercent = 25;
  };
  environment.systemPackages = with pkgs; [
    pciutils nvme-cli vulkan-tools rocmPackages.rocminfo
  ];
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  system.stateVersion = "26.11";
}
