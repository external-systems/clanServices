# The directory a monitoring target's node exporter reads
# (specs/host-services.md §9.7): a service of this repo writes its own
# metrics there as `<name>.prom`, and no port opens for them.
"/run/clan-metrics"
