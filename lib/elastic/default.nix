# Where an elastic worker finds what it learned at boot (./elastic.py).
_: rec {
  place = "/run/clan-elastic";
  files = {
    authKey = "${place}/authkey";
    token = "${place}/token";
    apiCa = "${place}/kubeapi-ca.crt";
    apiClient = "${place}/kubeapi-client.pem";
  };
  # for a script: the name is known at run time only
  nameInShell = "$(cat /proc/sys/kernel/hostname)";
  label = "clan.lol/elastic";
}
