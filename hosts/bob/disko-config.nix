## OS disk only - bob's 931G Kingston NVMe (currently /boot/efi + /boot +
## ubuntu-vg root). bob's three SATA SSDs (sda/sdb/sdc - old
## frigate-vg/backup/loki data) are NOT listed here, so disko never
## touches them; only the NVMe OS disk is wiped.
{
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/disk/by-id/nvme-KINGSTON_SNVS1000G_50026B7685D40A2F";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "1G";
              type = "EF00";
              content = { type = "filesystem"; format = "vfat"; mountpoint = "/boot"; };
            };
            root = {
              size = "100%";
              content = { type = "filesystem"; format = "ext4"; mountpoint = "/"; };
            };
          };
        };
      };
    };
  };
}
