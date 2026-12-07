# Multi-Cloud Support

An index of all tooling and documentation related to the Multi-Cloud feature.

## Documentation

Main guide:

[Multi-Cloud Support](docs/multicloud.md) (overview, setup walkthrough, troubleshooting)

More in-depth references:

[Provider Manager](docs/provider-manager.md) (lifecycle states, demand detection, idle teardown, activation failures)  
[Quick Demo Pipeline](docs/quick-demo.md) (fast peering/offloading test with an optional GPU training step)  
[Setup Script Reference](docs/easy-setup-info.md) (options and defaults for scripts)  
[Multi-Cloud Setup Guide](docs/multi-cloud-setup.md) (the same setup done by hand; kept for reference)  
[Verda Instance Setup Guide](docs/verda-instance-setup.md) (creating the provider VM in the Verda web console)

## Tools

Typical usage only consists of the following four tools:

[mcctl.sh](tools/mcctl.sh) (the tool you run: start/status/log/demand/problem/teardown/stop)  
[configure.sh](tools/configure.sh) (one-time organizer configuration wizard; writes `multicloud.conf`)  
[consumer-setup.sh](tools/consumer-setup.sh) (local environment install: jq, Verda CLI, liqoctl + Liqo, offload admission policy)  
[run-quick-demo.sh](tools/run-quick-demo.sh) (run the quick demo pipeline on demand + placement report, optionally on the provider GPU with `--gpu`)  

These scripts are either utilized by the previous tools, or can be optionally used on their own:

[multicloud-manager.sh](tools/multicloud-manager.sh) (provider VM lifecycle manager daemon behind `mcctl.sh`)  
[multicloud-setup.sh](tools/multicloud-setup.sh) (provision or reuse the Verda cluster and peer it; run by the manager)  
[liqo-cleanup.sh](tools/liqo-cleanup.sh) (unpeer and optionally power off/delete the VM; run by the manager)  
[cluster-setup-verda.sh](tools/cluster-setup-verda.sh) (provider VM bootstrap: k3s, Liqo, optional NVIDIA toolkit; run by `multicloud-setup.sh`)  
[provider-activity.sh](tools/provider-activity.sh) (shared "provider is busy" rule)  
[offload-admission-policy.yaml](tools/offload-admission-policy.yaml) (lets a GPU pod wait for a provider that does not exist yet; installed by `consumer-setup.sh`)  
[monitor-verda-activity.sh](tools/monitor-verda-activity.sh) (standalone idle monitor for setups without the manager)

## Pipelines

[pipelines/quick_demo](pipelines/quick_demo) (lightweight 3-step Kubeflow demo pipeline
used by run-quick-demo.sh to test peering/offloading between the consumer and provider
clusters in minutes instead of the longer full demo pipeline run; includes a GPU train
step that exercises an offloaded provider GPU)
