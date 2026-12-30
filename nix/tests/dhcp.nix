{
  pkgs,
  workerPackage,
  workerModule,
}: let
  python = pkgs.python3.withPackages (p: [p.websockets]);
  fixtures = pkgs.runCommand "yellow-dog-dhcp-fixtures" {} ''
    mkdir "$out"
    cp ${./dhcp.py} "$out/dhcp.py"
    cp ${../../scripts/e2e/worker_dhcp_lan.py} "$out/worker_dhcp_lan.py"
    cp ${../../scripts/e2e/dhcp_lan_client.py} "$out/dhcp_lan_client.py"
  '';
in
  pkgs.testers.runNixOSTest {
    name = "yellow-dog-dhcp";

    nodes.worker = {lib, ...}: {
      imports = [workerModule];
      services.yellow-dog-worker = {
        enable = true;
        package = workerPackage;
        bootstrapFile = "/run/dhcp-test/bootstrap.toml";
      };
      # Create credentials in the guest before starting the actual service.
      systemd.services.yellow-dog-worker.wantedBy = lib.mkForce [];
      networking.hosts."127.0.0.1" = ["management.test"];
      networking.dhcpcd.denyInterfaces = ["ydlan0"];
      networking.firewall.interfaces.ydlan0.allowedUDPPorts = [67 547];
      # DHCPDISCOVER arrives without a routable source address.
      networking.firewall.checkReversePath = false;
      environment.systemPackages = [pkgs.iproute2 pkgs.procps pkgs.util-linux pkgs.openssl];
      virtualisation.memorySize = 1536;
      virtualisation.cores = 2;
      virtualisation.diskSize = 4096;
    };

    testScript = ''
      worker.start()
      worker.wait_for_unit("multi-user.target")
      worker.succeed("install -d -m 0700 /run/dhcp-test")
      try:
          print(worker.succeed("${python}/bin/python3 -Bu ${fixtures}/dhcp.py ${workerPackage}/bin/yellow_dog_worker", timeout=240))
      finally:
          print(worker.succeed("journalctl -u yellow-dog-worker --no-pager"))
    '';
  }
