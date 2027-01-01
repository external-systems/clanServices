# The size of the pod block the controller-manager hands each node, which
# the node then announces on the tailnet. One source for both, published in the kube_cluster facts as network.podMaskSizeV4/V6.
{
  ipv4 = 24;
  ipv6 = 64;
}
