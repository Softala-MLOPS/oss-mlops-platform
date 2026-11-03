# Verda Instance Setup Guide

> **Shortcut:** [multicloud-setup.sh](../tools/multicloud-setup.sh) can create this
> instance for you through the Verda API (SSH key included) - see
> [easy-setup-info.md](./easy-setup-info.md). The manual web-console flow
> below is kept for reference.

1. Go to **Cloud Project > Instances > Create Instance**

2. Choose instance type:
   - **On-Demand** for important or long-running workloads.
   - **Spot** for testing and short development sessions.
   - **CPU** for testing; choose a GPU if your workload requires one.

3. Configure the instance:
   - **Location:** Closest location or whatever has the needed resources available.
   - **OS:** Ubuntu 24.04 + latest CUDA version for GPU instances, plain Ubuntu 24.04 without CUDA for CPU instances (choose this from the dropdown menu)
   - **Storage:** 50 GB (included in the OS volume, you can skip the **Additional Storage** section)

> **Note:** Prefer using the same Ubuntu version on both clusters. The multi-cloud setup has been tested to work with a newer Ubuntu version for the OSS-MLOps Platform environment, and 24.04 here, but maximum compatibility is preferred.

4. Add SSH key(s): **SSH Keys > Add New Key**

   Add your SSH public key and a descriptive name. Adding SSH keys can also be done from the menu on the left, under **Project Management > Credentials**.

5. Add the latest working version of [cluster-setup-verda.sh](../tools/cluster-setup-verda.sh) as a startup script.

   If you forget to add the script during instance creation, you can also clone the repo and run the script manually once you've deployed the instance and logged in with SSH. The script has a special flag that needs to be enabled if you need GPU support. Inspect the script's comments for details.

6. **Deploy now**

    Deployment may take a couple minutes. Once the instance is running, open its settings, copy the SSH connection information, and connect. By default, the root user is used. Also write down the public IP, as it'll be needed later for setting up the multi-cloud connection.

    For a comprehensive guide, consult [Verda's documentation](https://docs.verda.com/cpu-and-gpu-instances/set-up-a-gpu-instance/).
