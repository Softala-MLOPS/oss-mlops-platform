# Multi-Cloud Support

Repository for OSS-MLOps Multi-Cloud Support subgroup.

The goal of the group is to find a solution for sharing Kubernetes resources between clusters. The main goal is to offload additional resources to clusters which have available resources.

The testing environment is a cPouta VM in CSC and a VM in Verda. The consumer cluster runs k8s with kind (OSS-MLOps Platform) on cPouta, and the provider cluster runs k3s on Verda, orchestrated using the open-source software [Liqo](https://docs.liqo.io/en/v1.2.0/).

## Documentation

[Multi-Cloud Setup Guide](docs/multi-cloud-setup.md)  
[Verda Instance Setup Guide](docs/verda-instance-setup.md)  
[Easy Multi-Cloud Setup: Info](docs/easy-setup-info.md)  

## Tools

[cluster-setup-verda.sh](tools/cluster-setup-verda.sh)  
[liqo-cleanup.sh](tools/liqo-cleanup.sh)  
[monitor-verda-activity.sh](tools/monitor-verda-activity.sh)  
[multicloud-setup.sh](tools/multicloud-setup.sh)
