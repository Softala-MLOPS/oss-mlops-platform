# Verda Instance Setup Guide

Creating the provider VM in the Verda web console. The automated equivalent is
[multicloud.md](./multicloud.md): `./mcctl.sh start` provisions the VM
through the Verda API, and the flags it passes are listed in
[easy-setup-info.md](./easy-setup-info.md). The manual flow below is kept for
reference.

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

5. Add the provider bootstrap as a startup script.

   [`../tools/cluster-setup-verda.sh`](../tools/cluster-setup-verda.sh) needs
   [`../tools/liqo-version.conf`](../tools/liqo-version.conf) next to it (both
   ends must install the same Liqo release), or an explicit `LIQO_VERSION`
   override in the script. For GPU support, also set
   `ENABLE_NVIDIA_TOOLKIT=true`.

   If you forget to add the script during instance creation, clone the repo and
   run it manually after logging in with SSH: `bash tools/cluster-setup-verda.sh`.

6. **Deploy now**

    Deployment may take a couple minutes. Once the instance is running, open its settings, copy the SSH connection information, and connect. By default, the root user is used. Also write down the public IP, as it'll be needed later for setting up the multi-cloud connection.

    For a comprehensive guide, consult [Verda's documentation](https://docs.verda.com/cpu-and-gpu-instances/set-up-a-gpu-instance/).
