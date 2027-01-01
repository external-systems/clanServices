<!-- .slide: data-background-gradient="radial-gradient(circle at 70% 30%, #3a2a22, #141413 70%)" data-transition="zoom" class="title-slide" -->

<p>
<img class="icon" style="height:2.2em" src="icons/nixos.svg" alt="NixOS">
<img class="icon" style="height:2.2em" src="icons/kubernetes.svg" alt="Kubernetes">
<img class="icon" style="height:2.2em" src="icons/cilium.svg" alt="Cilium">
<img class="icon" style="height:2.2em" src="icons/wireguard.svg" alt="WireGuard">
</p>

<p class="kicker">External Systems</p>

# Kubernetes cluster clanServices

<h2>One inventory. Clusters you can prove.</h2>

<p class="hint">→ next topic · ↓ deeper · F full screen · Esc overview · S speaker notes</p>

Note:
Declare machines and clusters in one clan inventory file and get Kubernetes
clusters whose bootstrap and data plane are checked at eval time and proven
in NixOS VM tests. Right arrow for the next topic, down arrow for detail.

---

<!-- .slide: data-background-gradient="radial-gradient(circle at 50% 70%, #3a3226, #1f1e1d 70%)" -->

<p class="kicker">The idea</p>

## One file in, clusters out

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 470" style="max-height:440px" xmlns="http://www.w3.org/2000/svg">
<rect x="30" y="120" width="270" height="220" rx="14" stroke="#e3c08d" stroke-width="2" fill="#e3c08d"/>
<image href="icons/lucide-file-text.svg" x="135" y="140" width="60" height="60"/>
<text x="165" y="238" font-size="28" text-anchor="middle" class="mono">inventory.nix</text>
<text x="165" y="272" font-size="19" fill="#b0aea5" text-anchor="middle">machines · tags</text>
<text x="165" y="298" font-size="19" fill="#b0aea5" text-anchor="middle">service instances</text>
<text x="165" y="324" font-size="19" fill="#b0aea5" text-anchor="middle">settings</text>
<line x1="305" y1="230" x2="375" y2="230" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="385" y="40" width="410" height="380" rx="14" stroke="#d97757" stroke-width="3" fill="none"/>
<image href="icons/nixos.svg" x="405" y="58" width="44" height="44"/>
<text x="610" y="90" font-size="27" fill="#d97757" text-anchor="middle" font-weight="700">clan + clanServices</text>
<g class="fragment fade-in" data-fragment-index="1">
<rect x="410" y="125" width="360" height="56" rx="10" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/lucide-network.svg" x="425" y="135" width="36" height="36"/>
<text x="480" y="162" font-size="22" text-anchor="start"><tspan class="mono">netif</tspan> · host links (IfState)</text>
<rect x="410" y="195" width="360" height="56" rx="10" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/wireguard.svg" x="425" y="205" width="36" height="36"/>
<text x="480" y="231" font-size="22" text-anchor="start"><tspan class="mono">headscale</tspan> · the tailnet</text>
<rect x="410" y="265" width="360" height="56" rx="10" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cncf-k3s.svg" x="425" y="277" width="36" height="32"/>
<text x="480" y="302" font-size="22" text-anchor="start"><tspan class="mono">k3s</tspan> or <tspan class="mono">rke2</tspan> · distro + PKI</text>
<rect x="410" y="335" width="360" height="56" rx="10" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cilium.svg" x="425" y="345" width="36" height="36"/>
<text x="480" y="372" font-size="22" text-anchor="start">Cilium bootstrap bundle</text>
</g>
<g class="fragment fade-in" data-fragment-index="2">
<line x1="800" y1="230" x2="870" y2="230" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="880" y="40" width="290" height="110" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/cncf-k3s.svg" x="898" y="62" width="40" height="34"/>
<text x="1040" y="88" font-size="23" text-anchor="middle">cluster a · k3s</text>
<image href="icons/lucide-server.svg" x="975" y="104" width="30" height="30"/>
<image href="icons/lucide-server.svg" x="1015" y="104" width="30" height="30"/>
<image href="icons/lucide-server.svg" x="1055" y="104" width="30" height="30"/>
<rect x="880" y="175" width="290" height="110" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/rancher.svg" x="896" y="200" width="46" height="24"/>
<text x="1040" y="223" font-size="23" text-anchor="middle">cluster b · rke2</text>
<image href="icons/lucide-server.svg" x="975" y="239" width="30" height="30"/>
<image href="icons/lucide-server.svg" x="1015" y="239" width="30" height="30"/>
<image href="icons/lucide-server.svg" x="1055" y="239" width="30" height="30"/>
<rect x="880" y="310" width="290" height="110" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/lucide-router.svg" x="900" y="335" width="36" height="36"/>
<text x="1050" y="360" font-size="23" text-anchor="middle">admins · entries</text>
<text x="1050" y="392" font-size="18" fill="#b0aea5" text-anchor="middle">routes only, no cluster</text>
</g>
<g class="fragment fade-in" data-fragment-index="3">
<image href="icons/flux-cd.svg" x="380" y="430" width="34" height="34"/>
<image href="icons/cncf-argo.svg" x="420" y="430" width="34" height="34"/>
<text x="470" y="456" font-size="22" fill="#e3c08d" text-anchor="start">day two: your GitOps repo owns the rest</text>
</g>
</svg>
</div>

Note:
Everything starts from the clan inventory: machines, tags and service
instances. The clanServices in this repo turn it into host links, an
encrypted transport, a Kubernetes distro and a Cilium bundle. Out come
clusters plus machines that only need routes, like admin laptops and entry
routers. After day one, a GitOps repo of your choice owns the day-2
products; Cilium and the guards stay with Nix.

---

<p class="kicker">Scope</p>

## Two day-one contracts

<div class="levels">
<div class="level sand">
<img src="icons/kubernetes.svg" alt="">
<b>Bootstrap</b>
<span class="muted" style="display:block">the cluster exists and is reachable</span>
<ul>
<li>install and join (k3s, rke2)</li>
<li>cluster PKI and rotation</li>
<li>per-node HAProxy API HA</li>
<li>one bundle, re-applied on change</li>
</ul>
</div>
<div class="level green">
<img src="icons/cilium.svg" alt="">
<b>Data plane</b>
<span class="muted" style="display:block">packets flow correctly</span>
<ul>
<li>Cilium native routing, no tunnel</li>
<li>FRR: BGP, BFD, Zebra</li>
<li>WireGuard per adjacency</li>
<li>ClusterMesh with selective peers</li>
</ul>
</div>
<div class="level">
<img src="icons/flux-cd.svg" alt="">
<b>Everything else</b>
<span class="muted" style="display:block">day-two GitOps</span>
<ul>
<li>proxies, cert-manager, DNS</li>
<li>storage, KubeVirt, CCMs</li>
<li>documented recipes</li>
<li>never rendered by clan</li>
</ul>
</div>
</div>

<div class="takeaway">Clan owns what must exist before GitOps can run. <strong>Nothing more.</strong></div>

Note:
Two contracts, both verifiable: the cluster exists and you can reach it,
and packets flow where they should and nowhere else. Everything that
lives inside the cluster after that is GitOps: we document it, we never
render it from the host.

---

<p class="kicker">Architecture</p>

## The stack, layer by layer

<div style="width:92%; margin:0 auto">
<div class="layer" style="border-left-color:#b0aea5"><span><img src="icons/flux-cd.svg" alt=""><img src="icons/cncf-argo.svg" alt=""><b>Day two</b> · GitOps</span><span>operator-owned, never clan-rendered</span></div>
<div class="layer" style="border-left-color:#c9789a"><span><img src="icons/cilium.svg" alt=""><b>Networking</b> · Cilium</span><span>native routing, no tunnel</span></div>
<div class="layer" style="border-left-color:#8fa876"><span><img src="icons/cncf-k3s.svg" alt=""><img src="icons/rancher.svg" alt=""><b>Distro</b> · k3s, rke2</span><span>thin services over one shared lib</span></div>
<div class="layer" style="border-left-color:#d97757"><span><img src="icons/wireguard.svg" alt=""><img src="icons/lucide-route.svg" alt=""><b>Transport</b> · the tailnet</span><span><code>headscale</code>, one network for all machines</span></div>
<div class="layer" style="border-left-color:#6a9bcc"><span><img src="icons/nixos.svg" alt=""><img src="icons/lucide-network.svg" alt=""><b>Host</b> · NixOS + IfState</span><span><code>netif</code>, live reconcile, no reboot</span></div>
<div class="layer" style="border-left-color:#e3c08d"><span><img src="icons/lucide-package.svg" alt=""><b>Packaging</b> · <code>pkgs</code> flake</span><span>pins, overlays, airgap artifacts</span></div>
</div>

Note:
Read it bottom up. The pkgs flake pins nixpkgs and builds every artifact.
NixOS and IfState own the host links. The tailnet carries traffic
between hosts. k3s or rke2 run on top, Cilium does pod networking, and the
operator's GitOps repo owns everything above that.

---

<p class="kicker">Host network</p>

## netif renders, IfState reconciles

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 300" style="max-height:300px" xmlns="http://www.w3.org/2000/svg">
<rect x="20" y="60" width="250" height="150" rx="14" stroke="#e3c08d" stroke-width="2" fill="#e3c08d"/>
<image href="icons/lucide-network.svg" x="120" y="78" width="50" height="50"/>
<text x="145" y="160" font-size="24" text-anchor="middle" class="mono">netif</text>
<text x="145" y="190" font-size="18" fill="#b0aea5" text-anchor="middle">links · VLAN · bond · bridge</text>
<line x1="275" y1="135" x2="320" y2="135" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="325" y="60" width="260" height="150" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/lucide-file-cog.svg" x="430" y="78" width="50" height="50"/>
<text x="455" y="160" font-size="20" text-anchor="middle" class="mono">ifstate.settings</text>
<text x="455" y="190" font-size="18" fill="#b0aea5" text-anchor="middle">one YAML per host</text>
<line x1="590" y1="135" x2="635" y2="135" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="640" y="60" width="250" height="150" rx="14" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<image href="icons/lucide-refresh-cw.svg" x="740" y="78" width="50" height="50"/>
<text x="765" y="160" font-size="20" text-anchor="middle" class="mono">ifstatecli apply</text>
<text x="765" y="190" font-size="18" fill="#b0aea5" text-anchor="middle">netlink, in place</text>
<line x1="895" y1="135" x2="940" y2="135" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="945" y="60" width="235" height="150" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/lucide-cpu.svg" x="1037" y="78" width="50" height="50"/>
<text x="1062" y="160" font-size="22" text-anchor="middle">kernel</text>
<text x="1062" y="190" font-size="18" fill="#b0aea5" text-anchor="middle">links · addrs · routes</text>
<g class="fragment fade-in">
<text x="600" y="260" font-size="22" fill="#e3c08d" text-anchor="middle">FRR owns dynamic routes · Cilium owns its devices and table 200</text>
</g>
</svg>
</div>

<ul class="ticks">
<li>Changes apply live; no reboot, no systemd-networkd, no scripted units</li>
<li><code>ifstatecli check</code> is the dry run; multi-instance <code>netif</code> rejects conflicts at eval</li>
</ul>

Note:
netif is multi-instance: one instance per segment, each owning
specific links. It renders a single IfState configuration per host, and
IfState reconciles the kernel over netlink without a reboot. FRR and
Cilium own their own objects; IfState is told to leave them alone.

---

<!-- .slide: data-background-gradient="radial-gradient(circle at 50% 30%, #2f2a26, #1f1e1d 70%)" -->

<p class="kicker">Transport</p>

## One tailnet under everything

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 440" style="max-height:420px" xmlns="http://www.w3.org/2000/svg">
<rect x="500" y="30" width="200" height="90" rx="14" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<image href="icons/lucide-server.svg" x="514" y="56" width="36" height="36"/>
<text x="620" y="70" font-size="21" text-anchor="middle">Headscale</text>
<text x="620" y="98" font-size="16" fill="#b0aea5" text-anchor="middle">names, keys, policy</text>
<rect x="60" y="310" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cncf-k3s.svg" x="74" y="336" width="36" height="36"/>
<text x="180" y="350" font-size="21" text-anchor="middle">node</text>
<text x="180" y="378" font-size="16" fill="#b0aea5" text-anchor="middle">server</text>
<rect x="350" y="310" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cncf-k3s.svg" x="364" y="336" width="36" height="36"/>
<text x="470" y="350" font-size="21" text-anchor="middle">node</text>
<text x="470" y="378" font-size="16" fill="#b0aea5" text-anchor="middle">agent</text>
<rect x="640" y="310" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/lucide-server.svg" x="654" y="336" width="36" height="36"/>
<text x="760" y="350" font-size="21" text-anchor="middle">monitoring</text>
<text x="760" y="378" font-size="16" fill="#b0aea5" text-anchor="middle">no node</text>
<rect x="930" y="310" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/lucide-user.svg" x="944" y="336" width="36" height="36"/>
<text x="1050" y="350" font-size="21" text-anchor="middle">laptop</text>
<text x="1050" y="378" font-size="16" fill="#b0aea5" text-anchor="middle">anywhere</text>
<line x1="265" y1="355" x2="345" y2="355" stroke="#8fa876" stroke-width="3"/>
<line x1="555" y1="355" x2="635" y2="355" stroke="#8fa876" stroke-width="3"/>
<line x1="845" y1="355" x2="925" y2="355" stroke="#8fa876" stroke-width="3"/>
<g class="fragment fade-in" data-fragment-index="1">
<line x1="560" y1="125" x2="170" y2="305" stroke="#e3c08d" stroke-width="2" data-dash/>
<line x1="590" y1="125" x2="460" y2="305" stroke="#e3c08d" stroke-width="2" data-dash/>
<line x1="615" y1="125" x2="740" y2="305" stroke="#e3c08d" stroke-width="2" data-dash/>
<line x1="645" y1="125" x2="1030" y2="305" stroke="#e3c08d" stroke-width="2" data-dash/>
<text x="130" y="180" font-size="20" fill="#e3c08d" text-anchor="start">dashed: who exists, who may talk</text>
<text x="130" y="210" font-size="20" fill="#8fa876" text-anchor="start">solid: WireGuard, machine to machine</text>
</g>
</svg>
</div>

<p class="fragment fade-up">Peers are found <strong>by tag</strong>: a new node needs no deploy on the others.</p>

Note:
The clan runs its own Headscale. Machines talk directly over WireGuard, or
through a relay when no direct path exists. The policy between them is
generated from what each service exports. Cilium routes pods natively over
it, without a tunnel of its own.

---

<p class="kicker">Public traffic</p>

## The entry spreads, the client's address stays

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 320" style="max-height:320px" xmlns="http://www.w3.org/2000/svg">
<rect x="40" y="115" width="200" height="90" rx="14" stroke="#b0aea5" stroke-width="2" fill="#b0aea5"/>
<image href="icons/lucide-user.svg" x="54" y="141" width="36" height="36"/>
<text x="160" y="155" font-size="21" text-anchor="middle">client</text>
<text x="160" y="183" font-size="16" fill="#b0aea5" text-anchor="middle">its own address</text>
<rect x="430" y="115" width="200" height="90" rx="14" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<image href="icons/lucide-split.svg" x="444" y="141" width="36" height="36"/>
<text x="550" y="155" font-size="21" text-anchor="middle">entry</text>
<text x="550" y="183" font-size="16" fill="#b0aea5" text-anchor="middle">holds the address</text>
<rect x="880" y="15" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cncf-k3s.svg" x="894" y="41" width="36" height="36"/>
<text x="1000" y="55" font-size="21" text-anchor="middle">node</text>
<text x="1000" y="83" font-size="16" fill="#b0aea5" text-anchor="middle">ready pod</text>
<rect x="880" y="115" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cncf-k3s.svg" x="894" y="141" width="36" height="36"/>
<text x="1000" y="155" font-size="21" text-anchor="middle">node</text>
<text x="1000" y="183" font-size="16" fill="#b0aea5" text-anchor="middle">ready pod</text>
<rect x="880" y="215" width="200" height="90" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/cncf-k3s.svg" x="894" y="241" width="36" height="36"/>
<text x="1000" y="255" font-size="21" text-anchor="middle">node</text>
<text x="1000" y="283" font-size="16" fill="#b0aea5" text-anchor="middle">ready pod</text>
<line x1="245" y1="160" x2="420" y2="160" stroke="#faf9f5" stroke-width="2" data-arrow/>
<line x1="635" y1="150" x2="870" y2="65" stroke="#8fa876" stroke-width="2" data-arrow/>
<line x1="635" y1="160" x2="870" y2="160" stroke="#8fa876" stroke-width="2" data-arrow/>
<line x1="635" y1="170" x2="870" y2="255" stroke="#8fa876" stroke-width="2" data-arrow/>
</svg>
</div>

<ul class="ticks">
<li><code>edge</code>: the role <code>entry</code>, on a node or on a machine of its own</li>
<li>a node that dies takes its own connections, the others keep theirs</li>
<li><code>floating-ip</code> moves the address when the entry dies</li>
</ul>

Note:
The entry forwards each packet as it is, through a tunnel, to a node with a
ready pod. Answers leave by the entry. The public addresses are written
once, in the cluster's pool.

---

<p class="kicker">Load balancers</p>

## Where a Service IP lives

<div class="kinds">
<div class="kind"><img src="icons/lucide-split.svg" alt=""><code>shared-bgp</code><span>every node with a ready backend announces</span><span class="who">cluster-wide</span></div>
<div class="kind"><img src="icons/lucide-globe.svg" alt=""><code>public = true</code><span>reached from outside through an <code>edge</code> entry</span><span class="who">opt-in per pool</span></div>
</div>

<div class="takeaway">Cilium LB IPAM <strong>allocates</strong>; BGP says <strong>who serves the address</strong>. A Service that names no pool gets no address (no Node IPAM).</div>

Note:
Allocation and delivery are separate. A floating address is moved by
floating-ip between the entries. Eval rejects what cannot work: a pool that holds a node address,
or more than 1024 addresses per family.

---

<p class="kicker">Many clusters</p>

## ClusterMesh, peered on purpose

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 380" style="max-height:380px" xmlns="http://www.w3.org/2000/svg">
<rect x="80" y="130" width="250" height="130" rx="16" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/kubernetes.svg" x="100" y="150" width="44" height="44"/>
<text x="230" y="182" font-size="26" text-anchor="middle">cluster A</text>
<text x="205" y="230" font-size="18" fill="#b0aea5" text-anchor="middle">k3s</text>
<rect x="475" y="130" width="250" height="130" rx="16" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/kubernetes.svg" x="495" y="150" width="44" height="44"/>
<text x="625" y="182" font-size="26" text-anchor="middle">cluster B</text>
<text x="600" y="230" font-size="18" fill="#b0aea5" text-anchor="middle">rke2</text>
<rect x="870" y="130" width="250" height="130" rx="16" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/kubernetes.svg" x="890" y="150" width="44" height="44"/>
<text x="1020" y="182" font-size="26" text-anchor="middle">cluster C</text>
<text x="995" y="230" font-size="18" fill="#b0aea5" text-anchor="middle">k3s</text>
<line x1="335" y1="195" x2="470" y2="195" stroke="#8fa876" stroke-width="3"/>
<line x1="730" y1="195" x2="865" y2="195" stroke="#8fa876" stroke-width="3"/>
<text x="402" y="180" font-size="18" fill="#8fa876" text-anchor="middle">peered</text>
<text x="797" y="180" font-size="18" fill="#8fa876" text-anchor="middle">peered</text>
<g class="fragment fade-in">
<polyline points="205,265 205,330 995,330 995,265" stroke="#c9789a" stroke-width="2" fill="none" data-dash/>
<line x1="585" y1="315" x2="615" y2="345" stroke="#c9789a" stroke-width="4"/>
<line x1="615" y1="315" x2="585" y2="345" stroke="#c9789a" stroke-width="4"/>
<text x="600" y="372" font-size="20" fill="#c9789a" text-anchor="middle">not peered: no routes, no global Services</text>
</g>
</svg>
</div>

<p>Built, and <strong>off</strong>: no two clusters are linked until somebody names the pair.</p>

Note:
Every cluster is ready for ClusterMesh. Linking two over the tailnet is
planned. Peering is symmetric and not transitive: A and C may both peer with
B and still not see each other.

---

<p class="kicker">Day one to day two</p>

## One bundle, always Nix-owned

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 300" style="max-height:300px" xmlns="http://www.w3.org/2000/svg">
<rect x="20" y="70" width="260" height="140" rx="14" stroke="#e3c08d" stroke-width="2" fill="#e3c08d"/>
<image href="icons/lucide-package.svg" x="125" y="86" width="50" height="50"/>
<text x="150" y="168" font-size="22" text-anchor="middle">kubenix renders</text>
<text x="150" y="194" font-size="17" fill="#b0aea5" text-anchor="middle">one manifest set</text>
<line x1="285" y1="140" x2="325" y2="140" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="330" y="70" width="260" height="140" rx="14" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<image href="icons/kubernetes.svg" x="435" y="86" width="50" height="50"/>
<text x="460" y="168" font-size="22" text-anchor="middle">server-side apply</text>
<text x="460" y="194" font-size="17" fill="#b0aea5" text-anchor="middle">one writer: clusterInit</text>
<line x1="595" y1="140" x2="635" y2="140" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="640" y="70" width="260" height="140" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/github-light.svg" x="720" y="86" width="44" height="44"/>
<image href="icons/flux-cd.svg" x="776" y="86" width="44" height="44"/>
<text x="770" y="168" font-size="22" text-anchor="middle">repair timer</text>
<text x="770" y="194" font-size="17" fill="#b0aea5" text-anchor="middle">every 5 minutes</text>
<line x1="905" y1="140" x2="945" y2="140" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="950" y="70" width="230" height="140" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/lucide-refresh-cw.svg" x="1040" y="86" width="50" height="50"/>
<text x="1065" y="168" font-size="22" text-anchor="middle">GitOps repo</text>
<text x="1065" y="194" font-size="17" fill="#b0aea5" text-anchor="middle">day-2 products only</text>
<text x="600" y="270" font-size="22" fill="#e3c08d" text-anchor="middle">nothing host-resident · no distro manifests dir · clan never installs a GitOps controller</text>
</svg>
</div>

Note:
The whole day-one in-cluster surface is one kubenix-rendered manifest set
per cluster, applied by the clusterInit server at boot, on each changing
deploy and every 5 minutes with server-side apply. Cilium and the guards
stay Nix-owned: every server reports drift, the writer puts it back. The
GitOps repo owns ingress, certificates, storage and the rest.

---

<p class="kicker">Packaging</p>

## pkgs is the artifact authority

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 360" style="max-height:360px" xmlns="http://www.w3.org/2000/svg">
<rect x="20" y="30" width="400" height="300" rx="16" stroke="#e3c08d" stroke-width="3" fill="#e3c08d"/>
<image href="icons/nixos.svg" x="40" y="48" width="40" height="40"/>
<text x="245" y="78" font-size="24" text-anchor="middle" class="mono">external-systems/pkgs</text>
<text x="50" y="130" font-size="20" text-anchor="start">· nixpkgs and flake-parts pins</text>
<text x="50" y="166" font-size="20" text-anchor="start">· IfState and Kubernetes overlays</text>
<text x="50" y="202" font-size="20" text-anchor="start">· k3s and rke2 runtimes</text>
<text x="50" y="238" font-size="20" text-anchor="start">· committed Cilium manifest</text>
<text x="50" y="274" font-size="20" text-anchor="start">· per-system airgap images</text>
<line x1="425" y1="180" x2="495" y2="180" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="500" y="100" width="300" height="160" rx="16" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<text x="650" y="160" font-size="24" text-anchor="middle" class="mono">clanServices</text>
<text x="650" y="195" font-size="18" fill="#b0aea5" text-anchor="middle">follows pkgs, renders services</text>
<line x1="805" y1="180" x2="875" y2="180" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="880" y="100" width="300" height="160" rx="16" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/lucide-house.svg" x="900" y="118" width="36" height="36"/>
<text x="1040" y="160" font-size="24" text-anchor="middle" class="mono">home clan</text>
<text x="1030" y="195" font-size="18" fill="#b0aea5" text-anchor="middle">machines + inventory</text>
<image href="icons/lucide-hard-drive.svg" x="990" y="210" width="36" height="36"/>
</svg>
</div>

<div class="takeaway">Airgap-ready: <strong>every artifact is local at boot</strong>, and the last three Kubernetes minors per distro are pinned.</div>

Note:
One flake pins nixpkgs and builds everything that ships: runtimes,
overlays, the Cilium manifest and the airgap image tarballs. clanServices
follows those pins, and the home clan consumes clanServices.

---

<p class="kicker">Evidence</p>

## How we prove it

<div class="levels">
<div class="level sand">
<img src="icons/lucide-flask-conical.svg" alt="">
<b>Eval tests</b>
<span class="muted" style="display:block">in <code>checks</code></span>
<ul>
<li>nix-unit and assertions</li>
<li>every module covered</li>
<li><code>nix flake check</code> on every change</li>
</ul>
</div>
<div class="level green">
<img src="icons/lucide-cpu.svg" alt="">
<b>NixOS VM tests</b>
<span class="muted" style="display:block">in <code>legacyPackages.vmTests</code></span>
<ul>
<li>hermetic, sandboxed</li>
<li>each claim prints a <code>*_OK</code> marker</li>
<li>run with <code>vm-test</code>, side by side on euc-hel-0</li>
<li>logs in <code>.vm-tests/&lt;suite&gt;/</code></li>
</ul>
</div>
<div class="level">
<img src="icons/opentofu.svg" alt="">
<b>Cloud runs</b>
<span class="muted" style="display:block">planned</span>
<ul>
<li>terranix + OpenTofu</li>
<li>Hetzner and GCP first</li>
<li>ephemeral, destroyed after</li>
</ul>
</div>
</div>

<div class="takeaway">A claim is <strong>proven</strong> only when it names its suite and marker.</div>

Note:
checks stays static, so a full nix flake check is cheap and always run.
VM suites live outside checks; vm-test runs them on euc-hel-0, side by
side within the parallel budget, and reruns a suite that failed under
load alone. Each phase is a subtest, so the summary names what failed.
The contract only calls something proven when it names the suite and the
marker that suite prints.

---

<p class="kicker">Status</p>

## Where we are, honestly

<div class="cols">
<div>
<p class="kicker">Proven by VM suites</p>
<ul class="ticks">
<li>netif: one transaction, rollback, DHCP, SLAAC</li>
<li>the tailnet: policy by tag, relays, Headscale away</li>
<li>k3s and rke2: single, join, HA, elastic workers</li>
<li>public entries, floating addresses, monitoring</li>
<li>router: zones, NAT44, prefix delegation</li>
<li>host tuning: BBR, CAKE, RPS</li>
<li>hostile suites: an attacker beside every area</li>
</ul>
</div>
<div>
<p class="kicker">Planned</p>
<ul class="ticks todo">
<li>read-only kubeconfigs (D38)</li>
<li>upstream kubeadm distro (D23)</li>
<li>remote-builder redesign</li>
<li>facts, a materializer, synthetic clans</li>
<li>real clouds and Proxmox</li>
</ul>
</div>
</div>

Note:
The left column has VM suites behind it (`vm-test --list` prints them),
each with a final marker. The right column is decided and not built.

---

<!-- .slide: data-background-gradient="radial-gradient(circle at 30% 70%, #3a2a22, #141413 70%)" -->

<p class="kicker">Next</p>

## What comes next

<div class="cols">
<div>
<p class="kicker">No cloud account needed</p>
<ul class="ticks todo">
<li>freeze the design, then add regression protection</li>
<li>underlay facts and a materializer</li>
<li>synthetic clans: NAT pairs, 100 machines</li>
<li>egress through one machine</li>
</ul>
</div>
<div>
<p class="kicker">Cloud</p>
<ul class="ticks todo">
<li>terranix and OpenTofu on Hetzner and GCP</li>
<li>Proxmox guests</li>
<li>a rehearsal of the home fleet</li>
</ul>
</div>
</div>

<p>The design comes first: the hardening rounds are built, the design is not frozen yet.</p>

<p class="hint">↓ where it runs · cloud to clan</p>

Note:
All of this is planned. The left column runs entirely in Nix and VM
tests. Only the right column needs cloud accounts or the Proxmox host.

--

<!-- .slide: data-transition="fade" -->

## Where it runs: stability first

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 400" style="max-height:400px" xmlns="http://www.w3.org/2000/svg">
<rect x="40" y="70" width="380" height="270" rx="16" stroke="#e3c08d" stroke-width="2" fill="#e3c08d"/>
<image href="icons/lucide-map-pin.svg" x="60" y="88" width="34" height="34"/>
<text x="250" y="114" font-size="26" text-anchor="middle">Texas · home</text>
<image href="icons/lucide-router.svg" x="70" y="150" width="40" height="40"/>
<text x="125" y="177" font-size="19" text-anchor="start">NixOS router, XGS-PON</text>
<image href="icons/lucide-server.svg" x="70" y="205" width="40" height="40"/>
<text x="125" y="232" font-size="19" text-anchor="start">bare-metal servers</text>
<image href="icons/proxmox.svg" x="70" y="262" width="40" height="40"/>
<text x="125" y="288" font-size="19" text-anchor="start">Proxmox guests</text>
<rect x="780" y="70" width="380" height="270" rx="16" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/lucide-map-pin.svg" x="800" y="88" width="34" height="34"/>
<text x="990" y="114" font-size="26" text-anchor="middle">Europe · cloud</text>
<image href="icons/hetzner.svg" x="810" y="150" width="40" height="40"/>
<text x="865" y="177" font-size="19" text-anchor="start">Hetzner, Helsinki</text>
<image href="icons/google-cloud-platform.svg" x="810" y="205" width="40" height="40"/>
<text x="865" y="232" font-size="19" text-anchor="start">GCP</text>
<image href="icons/lucide-cloud.svg" x="810" y="262" width="40" height="40"/>
<text x="865" y="288" font-size="19" text-anchor="start">AWS, Azure later</text>
<line x1="425" y1="205" x2="775" y2="205" stroke="#d97757" stroke-width="3" data-dash/>
<text x="600" y="185" font-size="20" fill="#d97757" text-anchor="middle">≈130 ms · ±20 ms · ≤2% loss</text>
<text x="600" y="240" font-size="18" fill="#b0aea5" text-anchor="middle">the tailnet over the Internet</text>
<g class="fragment fade-in">
<text x="600" y="385" font-size="22" fill="#8fa876" text-anchor="middle">one cluster per place · a Service is local unless it asks to be global</text>
</g>
</svg>
</div>

Note:
Clients are in Texas, the first cloud machines in Helsinki. etcd does
not stretch over that link: each place has its own cluster.

--

<!-- .slide: data-transition="fade" -->

## Cloud to clan, and back

<div class="diagram">
<svg class="sketch" viewBox="0 0 1200 400" style="max-height:400px" xmlns="http://www.w3.org/2000/svg">
<rect x="20" y="40" width="250" height="120" rx="14" stroke="#e3c08d" stroke-width="2" fill="#e3c08d"/>
<image href="icons/lucide-file-text.svg" x="40" y="58" width="38" height="38"/>
<text x="170" y="86" font-size="20" text-anchor="middle" class="mono">inventory.nix</text>
<text x="145" y="130" font-size="17" fill="#b0aea5" text-anchor="middle">+ allocated vars</text>
<line x1="275" y1="100" x2="325" y2="100" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="330" y="40" width="250" height="120" rx="14" stroke="#6a9bcc" stroke-width="2" fill="#6a9bcc"/>
<image href="icons/nixos.svg" x="350" y="58" width="38" height="38"/>
<text x="470" y="86" font-size="21" text-anchor="middle">terranix</text>
<text x="455" y="130" font-size="17" fill="#b0aea5" text-anchor="middle" class="mono">config.tf.json</text>
<line x1="585" y1="100" x2="635" y2="100" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="640" y="40" width="250" height="120" rx="14" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<image href="icons/opentofu.svg" x="660" y="58" width="38" height="38"/>
<text x="780" y="86" font-size="21" text-anchor="middle">tofu apply</text>
<text x="765" y="130" font-size="17" fill="#b0aea5" text-anchor="middle">state in Hetzner S3</text>
<line x1="895" y1="100" x2="945" y2="100" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="950" y="40" width="230" height="120" rx="14" stroke="#d97757" stroke-width="2" fill="#d97757"/>
<image href="icons/hetzner.svg" x="970" y="58" width="34" height="34"/>
<image href="icons/google-cloud-platform.svg" x="1012" y="58" width="34" height="34"/>
<text x="1065" y="130" font-size="19" text-anchor="middle">machines</text>
<polyline points="1065,165 1065,240 1030,240" stroke="#faf9f5" stroke-width="2" fill="none" data-arrow/>
<rect x="800" y="200" width="225" height="120" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<text x="912" y="248" font-size="21" text-anchor="middle" class="mono">facts.json</text>
<text x="912" y="285" font-size="17" fill="#b0aea5" text-anchor="middle">IPs · MTU · MACs</text>
<line x1="795" y1="260" x2="745" y2="260" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="490" y="200" width="250" height="120" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<text x="615" y="248" font-size="21" text-anchor="middle">Nix materializer</text>
<text x="615" y="285" font-size="17" fill="#b0aea5" text-anchor="middle">full literal inventory</text>
<line x1="485" y1="260" x2="435" y2="260" stroke="#faf9f5" stroke-width="2" data-arrow/>
<rect x="180" y="200" width="250" height="120" rx="14" stroke="#8fa876" stroke-width="2" fill="#8fa876"/>
<image href="icons/lucide-terminal.svg" x="200" y="218" width="34" height="34"/>
<text x="320" y="245" font-size="20" text-anchor="middle">install + probe</text>
<text x="305" y="285" font-size="17" fill="#b0aea5" text-anchor="middle">then tofu destroy</text>
<text x="600" y="375" font-size="21" fill="#e3c08d" text-anchor="middle">ephemeral: nothing committed back · 4 h default, 24 h max · $100 a month</text>
</svg>
</div>

Note:
terranix turns the inventory and its allocated vars into OpenTofu JSON, so
there is no hand-written HCL. OpenTofu creates the machines and reports
what only the provider knows in facts.json. A pure Nix materializer turns
that into a full inventory, clan installs it, probes check it, and
everything is destroyed. Nothing is committed back.

---

<!-- .slide: data-background-gradient="radial-gradient(circle at 70% 30%, #3a2a22, #141413 70%)" class="title-slide" -->

<p class="kicker">Read more</p>

## The spec is the source of truth

<div class="tiles" style="font-size:1.35em; margin-top:0.8em">
<div class="tile"><img src="icons/lucide-file-text.svg" alt=""><b>specs/</b><span>the data plane contract</span></div>
<div class="tile"><img src="icons/lucide-layers.svg" alt=""><b>Docs site</b><span>architecture and services</span></div>
<div class="tile"><img src="icons/lucide-workflow.svg" alt=""><b>Decisions</b><span>ids that never change</span></div>
<div class="tile"><img src="icons/github-light.svg" alt=""><b>clanServices</b><span>external-systems on GitHub</span></div>
</div>

<p class="hint">Esc for an overview of every slide</p>

Note:
The data plane contract under specs/ in the repository is both the
contract and the status authority; SPEC.md is its index. The
documentation site explains the same content for people. Decision ids
keep their numbers, so code comments can cite them.
