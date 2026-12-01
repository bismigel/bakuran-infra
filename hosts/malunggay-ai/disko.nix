{
  # Lenovo ThinkStation P520c local NVMe layout:
  #   ESP (1G) + root (100G) + models (rest at /mnt/models, noatime)
  #
  # `/mnt/models` is dedicated local NVMe on purpose: Strata streams cold MoE experts from disk,
  # so storage latency directly dictates tok/s (never Longhorn, never NFS). Using `/mnt/models`
  # also lets `homelab-context`'s `facts hosts` derive the mount automatically.
  #
  # Samsung PM9A1 1 TB NVMe (`SAMSUNG MZVL21T0HCLR-00BL7`, PCIe 3.0 x4 on P520c), verified from
  # the live ISO on 2026-12-01 (`ls -la /dev/disk/by-id/nvme-*`). Gives ~850 GiB on `/mnt/models`.
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/disk/by-id/nvme-SAMSUNG_MZVL21T0HCLR-00BL7_S64PNX0TB07137";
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
