## OS disk only - the Kingston 480G SSD that currently holds Ubuntu's
## /boot/efi + /boot + ubuntu-vg/ubuntu-lv (root). encodeur's other disks
## (the backup-vg and backup-vg-frigate LVM volumes across the other
## Kingston SSDs) are untouched by this config - disko only formats what's
## listed here. Frigate itself already moved to bob in an earlier session,
## so nothing here is load-bearing, but the frigate LVM data still lives on
## those other disks and is deliberately left intact.
{
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = "/dev/disk/by-id/ata-KINGSTON_SA400S37480G_50026B77843E091E";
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
              };
            };
            root = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/";
              };
            };
          };
        };
      };
    };
  };
}
