{ config, pkgs, lib, llm-agents, ... }:

{
  networking.hostName = "agent";
  security.pki.certificateFiles = [ ./aibox-ca.pem ];

  # Nix is already part of NixOS. We only need to enable the modern CLI
  # and flakes.
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # SSH must not admit a session on a disposable root if mounting fails.
  systemd.services.aibox-home = {
    before = [ "sshd.service" ];
    requiredBy = [ "sshd.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.coreutils pkgs.util-linux ];
    script = ''
      mount -t 9p -o trans=virtio,version=9p2000.L,cache=mmap,nodev,nosuid aibox-home /home/agent
      chown agent:users /home/agent
      chmod 0700 /home/agent
    '';
  };

  # ---------------------------------------------------------------------------
  # User
  # ---------------------------------------------------------------------------

  users.users.agent = {
    isNormalUser = true;
    description = "AI agent";
    shell = pkgs.zsh;

    # Allows sudo.
    extraGroups = [
      "wheel"
    ];

    # Replace this with your actual public key.
    openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDXNvziLL1UxkbwWlm+ZcskAJvNtGN1viwkuG2ZEYMYE paul@workpad"
    ];
  };

  # Since this machine is deliberately disposable, passwordless sudo inside
  # the VM is reasonable. The isolation boundary is the VM, not sudo.
  security.sudo.wheelNeedsPassword = false;

  # ---------------------------------------------------------------------------
  # SSH
  # ---------------------------------------------------------------------------

  services.openssh = {
    enable = true;

    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  # The host attaches to the default Herdr session over the existing SSH link.
  systemd.services.herdr = {
    description = "Headless Herdr session for agent";
    wantedBy = [ "multi-user.target" ];
    requires = [ "aibox-home.service" ];
    after = [ "aibox-home.service" ];
    serviceConfig = {
      User = "agent";
      WorkingDirectory = "/home/agent";
      # Give panes the same tools, proxy and CA settings as an agent login.
      ExecStart = "${pkgs.zsh}/bin/zsh -lc 'exec ${pkgs.herdr}/bin/herdr server'";
      Restart = "on-failure";
      RestartSec = "2s";
    };
  };

  # SSH is automatically handled appropriately by the NixOS firewall when
  # services.openssh is enabled.
  networking.firewall.enable = true;

  # ---------------------------------------------------------------------------
  # Shell
  # ---------------------------------------------------------------------------

  programs.nix-ld.enable = true;
  programs.yazi.enable = true;
  programs.zsh.enable = true;

  programs.starship = {
    enable = true;
  };

  # ---------------------------------------------------------------------------
  # Hide zsh setup dialog
  # ---------------------------------------------------------------------------

  system.userActivationScripts.zshrc = ''
    touch "$HOME/.zshrc"
  '';

  # ---------------------------------------------------------------------------
  # Containers
  # ---------------------------------------------------------------------------

  virtualisation.podman = {
    enable = true;

    # Optional. Handy because agents frequently assume `docker` exists.
    dockerCompat = true;

    defaultNetwork.settings.dns_enabled = true;
  };

  # ---------------------------------------------------------------------------
  # Tools
  # ---------------------------------------------------------------------------

  environment.systemPackages = with pkgs; [
    # Base
    git
    sudo

    # Shell / CLI
    zsh
    zsh-completions
    starship
    tmux
    herdr
    ripgrep
    fd
    jq
    shellcheck
    dnsutils
    ranger
    htop
    fzf
    glab
    tuicr

    # Container tooling
    podman

    # Editors / coding agents
    neovim
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.pi
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code

    # Development environments
    devenv
    uv

    # Things I would add for an agent VM even though they weren't explicitly
    # in the original Containerfile.
    curl
    wget
    rsync
    tree
    file
    unzip
    zip
    less
    which
    gcc
    gnumake
    python3
    nodejs
  ];

  # ---------------------------------------------------------------------------
  # zsh defaults
  # ---------------------------------------------------------------------------

  environment.etc."zsh/zshrc.local".text = ''
    autoload -Uz compinit
    compinit

    eval "$(starship init zsh)"
  '';

  # Have the global zsh config source our small local config.
  programs.zsh.interactiveShellInit = ''
    source /etc/zsh/zshrc.local
  '';

  # ---------------------------------------------------------------------------
  # VM basics
  # ---------------------------------------------------------------------------

  # DHCP should be sufficient when attached to a normal libvirt NAT network.
  networking.useDHCP = lib.mkDefault true;

  networking.proxy = {
    default = "http://10.0.2.100:8888";
    noProxy = "127.0.0.1,localhost,::1";
  };

  environment.variables = let
    caBundle = "/etc/ssl/certs/ca-certificates.crt";
  in {
    # SSH and tmux can hide truecolor support from Pi's terminal detection.
    PI_TRUE_COLOR = "1";

    # Use the guest's CA bundle for clients that ship their own roots.
    NODE_EXTRA_CA_CERTS = caBundle; # Node.js (including Pi)
    REQUESTS_CA_BUNDLE = caBundle;  # Python Requests
    UV_SYSTEM_CERTS = "true";       # uv
    AWS_CA_BUNDLE = caBundle;       # AWS CLI / botocore

    # Compatibility with programs that only check uppercase variants.
    HTTP_PROXY  = "http://10.0.2.100:8888";
    HTTPS_PROXY = "http://10.0.2.100:8888";
    NO_PROXY    = "127.0.0.1,localhost,::1";
  };

  # No desktop environment, display manager, X11, etc.
  # NixOS is headless unless you explicitly configure those things.

  # Required by NixOS configurations.
  #
  # This is *not* the NixOS release you are currently using. It controls
  # compatibility defaults and should normally stay fixed after creation.
  system.stateVersion = "26.05";
}
