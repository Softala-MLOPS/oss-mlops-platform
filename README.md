# Multi-Cloud Support

Repository for OSS-MLOps Multi-Cloud Support subgroup.

The goal of the group is to find a solution for sharing Kubernetes resources between clusters. The main goal is to offload additional resources to clusters which have available resources.

The testing environment is a cPouta VM in CSC and a VM in Verda. The consumer cluster runs k8s with kind (OSS-MLOps Platform) on cPouta, and the provider cluster runs k3s on Verda, orchestrated using the open-source software [Liqo](https://docs.liqo.io/en/v1.2.0/).

## Documentation

[Multi-Cloud Setup Guide](docs/multi-cloud-setup.md) (manual setup)  
[Verda Instance Setup Guide](docs/verda-instance-setup.md) (Verda instance setup)  
[Easy Multi-Cloud Setup: Info](docs/easy-setup-info.md) (easy setup)  
[Quick Demo Pipeline: run on demand](docs/quick-demo.md) (fast peering/offloading test, no git commit needed)

## Tools

[cluster-setup-verda.sh](tools/cluster-setup-verda.sh) (Verda cluster setup)  
[liqo-cleanup.sh](tools/liqo-cleanup.sh) (peering cleanup)  
[monitor-verda-activity.sh](tools/monitor-verda-activity.sh) (peering activity monitoring)  
[multicloud-setup.sh](tools/multicloud-setup.sh) (easy Verda cluster + peering setup)  
[run-quick-demo.sh](tools/run-quick-demo.sh) (run the quick demo pipeline on demand + placement report)

## Pipelines

[pipelines/quick_demo](pipelines/quick_demo) (lightweight 3-step Kubeflow demo pipeline
used by run-quick-demo.sh to test peering/offloading between the consumer and provider
clusters in minutes instead of the longer full demo pipeline run)
