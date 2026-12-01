{
  # Lenovo ThinkStation P520c local NVMe layout:
  #   ESP (1G) + root (100G) + models (rest at /mnt/models, noatime)
  #
  # `/mnt/models` is dedicated local NVMe on purpose: Strata streams cold MoE experts from disk,
  # so storage latency directly dictates tok/s (never Longhorn, never NFS). Using `/mnt/models`
  # also lets `homelab-context`'s `facts hosts` derive the mount automatically.
  #
  # BEFORE RUNNING `nixos-anywhere`: boot the NixOS live ISO on the P520c, run
  # `ls -la /dev/disk/by-id/nvme-*`, and replace the placeholder device path below with the exact
  # non-partition by-id path (never a bare /dev/nvme0n1 letter, which changes by probe order).
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/disk/by-id/nvme-REPLACE_ME_ON_P520C";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            root = {
              size = "100G";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/";
              };
            };
            models = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/mnt/models";
                mountOptions = [ "noatime" ];
              };
            };
          };
        };
      };
    };
  };
}
