_: {
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 10;
    freeSwapThreshold = 10;
    freeMemKillThreshold = 5;
    freeSwapKillThreshold = 5;
    enableNotifications = false;
    extraArgs = [
      "--sort-by-rss"
      "--avoid"
      "^([.]?kitty(-wrapped)?|ssh|sshd(-session|-auth)?|tmux.*|systemd|systemd-logind|[(]sd-pam[)]|sddm|[.]?Hyprland(-wrapp)?|Xorg|[.]?quickshell(-wra)?|pipewire-pulse|wireplumber|scrd|dbus-daemon|dbus-broker.*|gpg-agent|ssh-agent)$"
      "--prefer"
      "^(electron|chrom|java|node|cc1plus|rustc|cargo|gcc)$"
    ];
  };
}
