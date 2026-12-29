"""What a machine outside the inventory learns at its start (specs/tailnet-services.md §9).

An elastic worker boots an image that holds no secret and no name. The
provider's metadata service hands over the user data `elastic-user-data`
made, and the machine's own id. This writes them to /run, each for
who reads it, and names the machine. Nothing starts before it: a machine without its
user data joins nothing.
"""
import json
import os
import pathlib
import re
import shutil
import sys
import time
import urllib.error
import urllib.request

LIMIT = 64 * 1024
# the file of each value, who reads it beside root, what it must look like
VALUES = {
    "authKey": ("authkey", None, r"[A-Za-z0-9_-]{16,256}"),
    "token": ("token", None, r"[A-Za-z0-9:._-]{16,512}"),
    "apiCa": ("kubeapi-ca.crt", "haproxy", r"(-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----\s*)+"),
    "apiClient": ("kubeapi-client.pem", "haproxy", r"(-----BEGIN [A-Z ]+-----[A-Za-z0-9+/=\s]+-----END [A-Z ]+-----\s*)+"),
}


def fetch(url, opener=None):
    """The provider's answer. Never through a proxy: it is on the link."""
    opener = opener or urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(url, timeout=3) as answer:
        body = answer.read(LIMIT + 1)
    if len(body) > LIMIT:
        raise ValueError(f"{url}: more than {LIMIT} bytes")
    return body.decode()


def checked(text, cluster):
    """The values of the user data; never a value in a message."""
    try:
        data = json.loads(text)
    except ValueError:
        raise ValueError("the user data is no JSON: make it with `elastic-user-data`") from None
    if not isinstance(data, dict) or data.get("clanElastic") != 1:
        raise ValueError("the user data is not of `elastic-user-data`, version 1")
    if data.get("cluster") != cluster:
        raise ValueError(f"the user data is for another cluster than this image's, '{cluster}'")
    for key, (_, _, form) in VALUES.items():
        if not isinstance(data.get(key), str) or not re.fullmatch(form, data[key]):
            raise ValueError(f"the user data has no valid '{key}'")
    return {key: data[key] for key in VALUES}


def node_name(cluster, instance):
    """New for every machine: a name used again brings back old pods."""
    name = f"{cluster}-{instance.strip().lower()}"
    if not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", name):
        raise ValueError("the machine's id at the provider makes no host name")
    return name


def put(place, values, give=shutil.chown):
    # others may pass, and find only what is theirs
    os.makedirs(place, mode=0o711, exist_ok=True)
    for key, (file, reader, _) in VALUES.items():
        path = pathlib.Path(place, file)
        with open(f"{path}.new", "w", opener=lambda name, flags: os.open(name, flags, 0o400)) as out:
            out.write(values[key].rstrip("\n") + "\n")
        if reader:
            give(f"{path}.new", reader, reader)
        os.replace(f"{path}.new", path)


def main(settings, get=fetch, sleep=time.sleep, give=shutil.chown):
    # the uplink may not be up yet
    for attempt in range(settings["tries"]):
        try:
            text = get(f"{settings['metadata']}/{settings['userDataPath']}")
            instance = get(f"{settings['metadata']}/{settings['instanceIdPath']}")
            break
        except (OSError, urllib.error.URLError) as error:
            print(f"the metadata service does not answer: {error}")
            sleep(2)
    else:
        sys.exit("no user data: this machine joins nothing")
    try:
        values = checked(text, settings["cluster"])
        name = node_name(settings["cluster"], instance)
    except ValueError as error:
        sys.exit(str(error))
    put(settings["place"], values, give)
    with open(settings["hostname"], "w") as file:
        file.write(name)
    print(f"this machine is {name}")


if __name__ == "__main__":
    with open(sys.argv[1]) as settings_file:
        main(json.load(settings_file))
