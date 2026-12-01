# Multi-Cloud Support

Repository for OSS-MLOps Multi-Cloud Support subgroup.

The goal of the group is to find a solution for sharing Kubernetes resources between clusters. The main goal is to offload additional resources to clusters which have available resources.

The testing environment is a cPouta VM in CSC and a VM in Verda. The consumer cluster runs k8s with kind (OSS-MLOps Platform) on cPouta, and the provider cluster runs k3s on Verda, orchestrated using the open-source software [Liqo](https://docs.liqo.io/en/v1.2.0/).

## Documentation

This is the main guide for the simplified setup script that also optionally automates setting up the external VM using the [Verda CLI tool](https://docs.verda.com/cli/):

[Easy Multi-Cloud Setup](docs/easy-setup-info.md)  

The above script bundles together manual steps that were in use previously. A guide for the manual steps are kept for referce, which can be found below. There's also a manual reference for setting up a VM instance from the Verda web-UI.

[Multi-Cloud Setup Guide](docs/multi-cloud-setup.md) (manual setup)  
[Verda Instance Setup Guide](docs/verda-instance-setup.md) (Verda instance setup)

[Quick Demo Pipeline](docs/quick-demo.md) (fast peering/offloading test, no git commit needed; `--gpu` variant trains on the provider GPU)

## Tools

[configure.sh](tools/configure.sh) (one-time organizer configuration wizard)  
[liqo-version.conf](tools/liqo-version.conf) (single source of truth for the Liqo version used by both ends)\
[consumer-setup.sh](tools/consumer-setup.sh) (local consumer/cPouta install: jq, Verda CLI, liqoctl + Liqo)\
[multicloud-setup.sh](tools/multicloud-setup.sh) (easy Verda cluster + peering setup)  
[liqo-cleanup.sh](tools/liqo-cleanup.sh) (peering cleanup)  
[cluster-setup-verda.sh](tools/cluster-setup-verda.sh) (Verda cluster setup)  
[monitor-verda-activity.sh](tools/monitor-verda-activity.sh) (peering activity monitoring)    
[run-quick-demo.sh](tools/run-quick-demo.sh) (run the quick demo pipeline on demand + placement report, optionally on the provider GPU with `--gpu`)

Long-running automation ([docs/provider-manager.md](docs/provider-manager.md)):

[multicloud-manager.sh](tools/multicloud-manager.sh) (provider VM lifecycle manager daemon)  
[mcctl.sh](tools/mcctl.sh) (control interface for the manager: start/status/demand/problem/teardown/stop)

## Pipelines

[pipelines/quick_demo](pipelines/quick_demo) (lightweight 3-step Kubeflow demo pipeline
used by run-quick-demo.sh to test peering/offloading between the consumer and provider
clusters in minutes instead of the longer full demo pipeline run; includes a GPU train
step that exercises an offloaded provider GPU)
