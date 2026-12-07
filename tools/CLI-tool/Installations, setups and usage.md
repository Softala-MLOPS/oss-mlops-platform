# Installations, setups and usage

**🚀 [Checking all necessary pre-installments](#step-0-checking-all-necessary-pre-installments)**   

**🚧 [Clone the main project repository](#clone-the-main-repository-to-your-local-folder)**

**⚙️ [Step 1: Installing local ML-OPS Platform](#step-1-installing-local-ml-ops-platform)**  
*Troubleshooting the local cluster:* ([link](#some-problem-solving-with-the-local-cluster))

**🔌 [Step 2: Portforwarding the Kubeflow Ports](#step-2-portforwarding-the-kubeflow-ports)**  
*And start the Jupyter Notebook:* ([link](#start-the-jupiter-notebook))

**📁 [Step 3: Creating repositories & Setting up the CI/CD Pipeline](#step-3-creating-the-repositories-and-setting-up-the-cicd-pipeline-with-the-tool)**

**🤖 [Step 4: Setting up the CI/CD Runner (in-cluster or local)](#step-4-setting-up-the-cicd-runner-in-cluster-or-local)**

**🏁 [Step 5: Starting the run on local ML-OPS Platform](#step-5-starting-runs-on-the-ml-ops-platform-instances)**  
*Including Possible Problems:* ([link](#possible-problems))
******

![MLOps platform Setup diagram](../resources/diagrams/MLOpsPlatformSetup.png)

## Step 0: Checking all necessary pre-installments:

### Pre-installments for each OS

<details>
  <summary>For Windows - before Ubuntu installation</summary>

  - Windows 10 or higher
  - At least 20GB of free disk space  
  - **Enable WSL & Install Ubuntu in order of following steps:**
    
- **Verify WSL is Enabled:**

  <aside>
  
  ***Ubuntu runs on top of WSL***
  
  If WSL isn't enabled, installing Ubuntu won't work as intended - 
  verify that WSL is enabled and properly configured ***before*** installing Ubuntu
  
  </aside>

  - **Check if WSL is enabled**

    Open Command Prompt or PowerShell

    ```bash
    wsl -l -v
    ```

    - If a list of Linux distributions with their version number is displayed (e.g., Ubuntu 2)
      
      ***If version is 2*** - WSL is enabled and you have a distribution installed
      
      ***If version is 1*** - upgrade version to 2, because WSL 2 is required for Docker Desktop
      
      ```bash
      wsl --set-version <DistributionName> 2
      ```

    - If a list of Linux distributions with their version number is ***not*** displayed

      Start button - type PowerShell - right-click Windows PowerShell - Run as administrator

      - Run the following commands

        ```bash
        dism.exe /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
        dism.exe /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
        ```

      - Restart computer

  - **Check if Ubuntu is installed**

    Open Command Prompt or PowerShell

    ```bash
    wsl -l -v
    ```

    - If Ubuntu appears in the list, Ubuntu is installed correctly
      
      ***If version is 2*** - Ubuntu install & version is correct - proceed to next step
      
      ***If version is 1*** - upgrade version to 2, because WSL 2 is required for Docker Desktop
      
      ```bash
      wsl --set-version Ubuntu 2
      ```

    - If Ubuntu does not appear in the list
      1. Open Microsoft Store
      2. Search for Ubuntu - Install  
  Your Ubuntu installation **must be at least version 24 LTS**.  
    _If your current version is older, please upgrade to meet this minimum requirement._  
      4. Launch the distribution from the Start Menu
      5. Complete the initial setup by creating a UNIX username and password

  - **Install Docker Desktop**

    - **Check if Docker Desktop is installed**

      Look for the Docker icon in the system tray
      
      ***or***
      
      Open Command Prompt / PowerShell

      ```bash
      docker --version
      ```

      - If Docker version is displayed
        
        Docker is installed - skip installation (skip the next step)
        
      - If Docker version is not displayed
        
        Docker is not installed - proceed to installation (proceed to the next step)

    - ***Install Docker for Windows***

      Open the following link in your browser: [https://www.docker.com/products/docker-desktop/](https://www.docker.com/products/docker-desktop/)
      
      - During installation ***select the WSL 2 based engine***

  - **Configure Docker for WSL**

    Open Docker Desktop
    
    Proceed to **Settings - General Tab**
    
    - Ensure that the option "Use the WSL 2 based engine" is selected
    
    Proceed to **Settings - Resources - WSL Integration**
    
    - Configure which WSL 2 distros you want to access Docker from - ***select both options***
      - Enable integration with my default WSL distro
      - Ubuntu
    
    Proceed to **Settings - Resources - Advanced** 
    
    <aside>
    
    Since Docker Desktop with the WSL 2 backend is used, ***resource limits*** (such as memory, CPU, and swap size) are ***managed by Windows via a configuration file instead of Docker Desktop's built-in settings***
    
    </aside>
    
    - The `.wslconfig` file is located in the Windows user's home directory.
      
      This file is read by WSL 2 on startup to apply resource limits and other configurations globally, ***regardless of where Docker Desktop itself is installed***
    
    - **Check if `.wslconfig` file exists**

      ```bash
      dir C:\Users\<YourUsername>\.wslconfig
      ```
      
  - **If `.wslconfig` file exists:**
    1. Open the `.wslconfig` file located in `C:\Users\<YourUsername>\.wslconfig`.
    2. Add or update the resource allocations by including the following lines:

       ```bash
       [wsl2]
       memory=10GB
       # Limits the WSL 2 VM to 10 GB of RAM *** (adjust as needed) ***
       ```

  - **If `.wslconfig` file does not exist:**
    1. Create a `.wslconfig` file in your Windows home directory in PowerShell with:
      ```bash
        notepad $env:USERPROFILE\.wslconfig
      ```    
    2. Open the newly created `.wslconfig` file and add the following configuration:
       ```bash
       [wsl2]
       memory=10GB
       # Limits the WSL 2 VM to 10 GB of RAM *** (adjust as needed) ***
       ```      
    3. You can check the that the config file is working by using the following command on the Linux terminal and reading the `Mem total` cell:
       ```bash
       free -h
       ```

  Continue with the Linux installation beneath after this.
  
</details>
  
<details>
  <summary>For Linux - Ubuntu (and WSL)</summary>
    
  - **Important:** Your Ubuntu installation **must be at least version 24 LTS**.  
    _If your current version is older, please upgrade to meet this minimum requirement._

  - **Check if Git is installed:**

    - Open your WSL shell or Ubuntu terminal.
    
    ```bash
    git --version
    ```
    - If a version is displayed, Git is installed – proceed to the next step.
    - If not, install Git by running:

      ```bash
      sudo apt update
      sudo apt install git -y
      ```
      
- **Install Additional Tools - Run all of the following commands in your WSL (Ubuntu) terminal**

  - **Ensure curl is installed**
    
      ```bash
      sudo apt update
      sudo apt install curl apt-transport-https -y
      ```
    
  - **Install GitHub CLI (gh):**
 
      ```bash
      sudo apt update
      sudo apt install gh -y
      ```

  - **Install Python (3.11 or later) & pip:**

      ```bash
      sudo apt update
      sudo apt install python3 python3-pip -y
      ```

      Verify the installations:

      ```bash
      python3 --version
      pip3 --version
      ```

  - **Install Kubernetes CLI (kubectl):**

    Version of atleast 1.28 of Kubernetes needed.

      ```bash
      # Download the latest Kubectl
      curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
      
      # Make it executable
      chmod +x ./kubectl
      
      # Move it to your user's executable PATH
      sudo mv ./kubectl /usr/local/bin/
      ```

  - **Install Kind and kustomize (as of Feb 2025 the platform setup fails with this for Linux and a manual install is recommended):**
   
      ```bash
      curl -Lo ./kind https://kind.sigs.k8s.io/dl/v0.14.0/kind-linux-amd64
      chmod +x ./kind
      sudo mv ./kind /usr/local/bin/kind
      ```

      ```bash
      curl -s "https://raw.githubusercontent.com/kubernetes-sigs/kustomize/master/hack/install_kustomize.sh" | bash -s -- 5.2.1
      chmod +x ./kustomize
      sudo mv ./kustomize /usr/local/bin/kustomize
      ```
      You can verify the installation:

      ```bash
      kind version
      kustomize version
      ```

  - **Install Jupyter Notebook using pip:**

      ```bash
      pip3 install notebook
      ```

      Verify the installation:

      ```bash
      jupyter notebook --version
      ```
</details>

<details>
<summary>For MacOs </summary>
  
- macOS 10.13 or higher
- At least 20GB of free disk space
- Homebrew 
```
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```
- Git 
```
brew install git
```
- GitHub CLI (gh) 
```
brew install gh
```
- Python (3.11 or later)
```
brew install python
```
Verify installation: 
```
python3 --version
pip3 --version
```

- Kubernetes CLI (atleast 1.28 required)

```
brew install kubectl
```

- Docker  https://docs.docker.com/desktop/setup/install/mac-install/

1. Open Docker Desktop 
2. Go to settings 
3. Go to resources 
4. Increade the disk usage to 20GB


- Jupiter Notebook
```
pip3 install notebook
```
Verify installation: 
```
jupyter notebook --version
```

</details>


### Clone the main repository to your local folder

```
git clone https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform.git
```


### Set your GitHub credentials (leave in the quotation marks they are required)
```
git config --global user.name "Your Name"
git config --global user.email "your.email@example.com"
```

### Authenticate with GitHub
```
gh auth login
```
> Choose: 
> 1. GitHub.com
> 2. HTTPS
> 3. Yes 
> 4. Login with a web browser 
> 5. Copy the code from the terminal and paste it to the Github 

******

## Step 1: Installing local ML-OPS platform

### Run the setup script in the main repository's folder:

```
./setup.sh
```
> Choose: 
>   1. [5] Standalone KFP and Kserve
>   2. Install local Docker registry? - no
>   3. Install Ray? (It requires ~4 additional CPUs) - no 
>   4. Install the in-cluster GitHub Actions runner (ARC)? - **yes** if you use GitHub (see [Step 4, Option A](#option-a-github-actions-with-the-in-cluster-arc-runner-recommended)), otherwise no
>   5. Use recommended Kubernetes version

> **Note:** The in-cluster CI/CD runners (Step 4) submit pipelines directly to the Kubeflow Pipelines API inside the cluster without authentication. This works with the **Standalone KFP** options (3–6). The full Kubeflow options (1–2) run KFP in multi-user mode, where the API requires an authenticated user; the in-cluster runner setup does not configure that authentication.
  

**The installation will take time and some of the pods can get stuck.** 

Checking the status of the pods:

```
kubectl get pods --all-namespaces
```

![Pods running](../resources/screenshots/podsRunning.png)

Ideally all the pods should be running

### Some problem solving with the local cluster


1. Deleting a pod incase of it getting stuck in a crash loop or an error:
```
kubectl delete pod -n <namespace> <pod_name>
```

The guides for this are scattered in here ./oss-mlops-platform/tree/main/tutorials/local_deployment but they predate the installer which is prefered to be used.


2. The run might fail at deploy-model step due to wine-quality inference service being already running. This can be solved by deleting the service:

```
kubectl delete inferenceservice wine-quality -n kserve-inference
```

<em><strong>Once you get all the pods running they should start up correctly each time you start the cluster again.</strong></em>

******

## Step 2: Portforwarding the Kubeflow ports

Every time you start up the cluster you have to portforward the ports from inside the containers so they can be accessed from for example your browser.

### Forward the ports

Run in the same terminal window: 
```
kubectl -n mlflow port-forward svc/mlflow 5000:5000
```

Open a new terminal window and run:

```
kubectl -n kubeflow port-forward svc/ml-pipeline-ui 8080:80
```

After this step you should be able to connect to the Kubeflow interface from http://localhost:8080/

### Default credential 
email address is `user@example.com` and the default password is `12341234`.

At this point you can test the cluster with the pipeline in a notebook for the stand alone kfp installation. Separate installation of Jupyter Notebook environment work for running the notebook. Jupyter Notebook installation guide: https://jupyter.org/install

Notebook location:
https://github.com/OSS-MLOPS-PLATFORM/oss-mlops-platform/blob/main/tutorials/demo_notebooks/demo_pipeline_standalone_kfp/demo-pipeline.ipynb


### Start the Jupiter Notebook

For MacOs and Windows (WSL):
```
jupyter notebook
```

A bit of notebook troubleshooting. Depending on the environment you are running the notebook from the environment might not recognize bash in the very first cell and you might want to try to delete the '%%bash' and add '!' in front of the 'pip install...':

```
!pip install kfp~=1.8.14
```

******

## Step 3: Creating the repositories and setting up the CI/CD pipeline with the tool

### How it works

The tool supports **GitHub**, **GitLab**, and **Bitbucket** as CI/CD platforms. At the start of the tool, you will be asked to select your preferred platform. The tool then creates the configuration repository locally and pushes it to the selected platform. When creating the configuration repository the tool also asks for environment variables, which are set up as platform secrets or variables. The working repository is then created from the local configuration repository.

> **Note:** You need an organization (GitHub), a group (GitLab), or a workspace (Bitbucket) where you have permissions to create and modify repositories and add secrets/variables. If you don't have the configuration repository created by the tool locally, you need to clone it to the local folder where you are trying to run the tool from.

### Run the tool on the terminal

- Navigate to the same level where the oss-mlops-project folder (but have to be outside of a repo folder) is on and run

- REASON: The tool will create repos in the folder you run the command in and you don't want to create git tracked folders within git tracked folder
    
```
oss-mlops-platform/tools/CLI-tool/create_gitrepo_devops_for_ml_work.sh
``` 

1. **Select your platform** — choose `1` for GitHub, `2` for GitLab, or `3` for Bitbucket
2. Enter the organization, group, or workspace slug. For GitLab, find the exact group name in the group URL; for Bitbucket, use the workspace slug.
3. Enter the name for configuration repository 
   - Please use a naming convention for config repo and working repos (f.ex. `confJames` and `workJames`) 
4. Create both configuration and working repositories (press Enter for the default option 4; option 2 creates only the configuration repository)
5. Interactively create config (option 1)
6. Use default Kubeflow endpoint
7. Use default Kubeflow username
8. Use default Kubeflow password
9. You can leave remote private key empty 
10. You don't have to specify remote cluster IP
11. You can leave remote cluster username empty 
12. The platform may ask for variables/secrets; you can leave optional values empty if you are not using them.
13. Enter the name for working repository

### Configuration File

The setup script asks you about configuring secrets using a config.yaml file. You can choose from options:

1. Create a new configuration file interactively. (Steps 5-12 above)
2. You can use an existing config.yaml inputed by giving a path to it. (For example one interactively and modified by hand)

Example config.yaml:
```
KUBEFLOW_ENDPOINT: "http://localhost:8080"
KUBEFLOW_USERNAME: "user@example.com"
KUBEFLOW_PASSWORD: "12341234"
REMOTE_CLUSTER_SSH_PRIVATE_KEY_PATH: "your/ssh/key/file/path"
REMOTE_CLUSTER_SSH_IP: "192.168.1.1"
REMOTE_CLUSTER_SSH_USERNAME: "user"
```

The scripts set variables at organization level (GitHub), group level (GitLab), or workspace level (Bitbucket). On GitHub and GitLab, repository-level secrets/variables can take precedence over organization/group-level values.
If a non-exact path for the SSH key file is passed, the script will search for the file containing the SSH key across the entire user home directory. This can be very slow on a populated drive (e.g. running the install script on bare metal Linux or MacOS).

******

## Step 4: Setting up the CI/CD Runner (in-cluster or local)

The generated **development** pipelines run on a runner **inside the local Kubernetes cluster** by default:

| Platform | In-cluster runner (default) | Selected in the pipeline with |
|---|---|---|
| GitHub | Actions Runner Controller (ARC) runner scale set | `runs-on: arc-mlops` |
| GitLab | GitLab Runner with the Kubernetes executor | `tags: [kubernetes]` |

An in-cluster runner starts a fresh pod for each job and reaches Kubeflow Pipelines through the cluster's internal address `http://ml-pipeline.kubeflow.svc.cluster.local:8888`. It doesn't need a `kubectl port-forward`, and your terminal doesn't have to stay open. The runner pods use no Docker-in-Docker, no Docker socket and no privileged mode. Each pod is deleted after its job.

You can still use a runner on your own computer instead. See the *Optional: local runner* sections below.

> **Requirements:** the in-cluster runners need a **Standalone KFP** deployment (options 3–6 in Step 1) and a running cluster. Install the runner after Step 1, from the root of the `oss-mlops-platform` repository. The cluster needs outbound internet access to GitHub/GitLab; no inbound ports are opened.

### Option A: GitHub Actions with the in-cluster ARC runner (recommended)

#### 1. Prepare the GitHub URL and token

1. Decide which GitHub URL the runner is registered to:
   - your **working repository**, for example `https://github.com/<ORG>/<WORKING_REPOSITORY>`, or
   - your **organization**, for example `https://github.com/<ORG>`, so that all repositories in the organization can use the runner.

   The runner accepts jobs only from the repository or organization it's registered to. The default value of `GITHUB_CONFIG_URL` in [`config.env`](../../config.env) points to the platform repository. Change it, or give the URL during installation as shown below.
2. Create a GitHub **personal access token (classic)** in GitHub under **Settings > Developer settings > Personal access tokens**:
   - repository URL: scope `repo`
   - organization URL: scope `admin:org` (you must be an organization owner)

   The token is only stored in the Kubernetes Secret `arc-github-secret`, not in `config.env` or `.platform/.config`. Don't commit or share it.

#### 2. Install ARC

**During the platform installation (Step 1):** answer **y** to *"Install the in-cluster GitHub Actions runner (ARC)?"*. The setup asks for the GitHub URL if `GITHUB_CONFIG_URL` is empty, and for the token without showing it. ARC is installed after the platform; Helm is installed automatically if it's missing.

To give the URL without editing `config.env`:

```bash
GITHUB_CONFIG_URL="https://github.com/<ORG>/<WORKING_REPOSITORY>" ./setup.sh
```

**On an already running cluster:** make sure `kubectl` points to the cluster (`kubectl config current-context` shows `kind-mlops-platform`). Install Helm if needed with `bash scripts/install_helm.sh`, then run:

```bash
read -s -p "GitHub PAT: " GITHUB_PAT; echo
export GITHUB_PAT
GITHUB_CONFIG_URL="https://github.com/<ORG>/<WORKING_REPOSITORY>" ./scripts/install_arc_runner.sh
unset GITHUB_PAT
```

The installer reads the ARC settings (`ARC_RUNNER_SCALE_SET_NAME`, `ARC_MIN_RUNNERS`, `ARC_MAX_RUNNERS` and the pinned versions) from `.platform/.config` if it exists, otherwise from `config.env`. You can run it again later, for example to register the runner to another repository.

#### 3. Verify

```bash
./scripts/test_arc_runner.sh
```

The script should end with `ARC controller and scale set are healthy.` In GitHub, the runner scale set `arc-mlops` appears under the repository's (or organization's) **Settings > Actions > Runners**. One idle runner pod is kept ready (`ARC_MIN_RUNNERS=1`):

```bash
kubectl get pods --namespace arc-system    # controller and listener
kubectl get pods --namespace arc-runners   # runner pods
```

If you change `ARC_RUNNER_SCALE_SET_NAME`, use the same value in `runs-on:` in the working repository's development workflows.

> The platform repository also contains a demo workflow, [`.github/workflows/arc-demo.yml`](../../.github/workflows/arc-demo.yml). It submits the development wine-quality pipeline through ARC and waits until the Kubeflow run has finished, so a green job means the KFP run succeeded. You can start it manually from the Actions tab, and it also runs on pushes to `development`. It only gets a runner when ARC is registered to the platform repository itself.

#### Optional: GitHub self-hosted runner on your local machine

Use this instead of ARC only if you want the jobs to run directly on your computer.

1. In GitHub, open your working repository's **Settings > Actions > Runners**, select **New self-hosted runner**, choose **Linux x64** (on Windows, use the WSL terminal) and run the displayed commands.
2. Keep the runner running while you want it to accept jobs. After a restart, start it again in the `actions-runner/` folder with `./run.sh`.
3. Change the development workflows in the working repository (`.github/workflows/run-*-in-development-environment.yml`):
   - `runs-on: arc-mlops` → `runs-on: self-hosted`
   - `KFP_ENDPOINT: http://ml-pipeline.kubeflow.svc.cluster.local:8888` → `KFP_ENDPOINT: http://localhost:8080`
4. Keep the KFP port-forward from Step 2 running (`kubectl -n kubeflow port-forward svc/ml-pipeline-ui 8080:80`). The internal cluster address can't be reached from outside the cluster.

To move a local runner to another repository, remove it in GitHub (GitHub shows the removal command) or delete the hidden `.runner` file in `actions-runner/`, then register it again with a new token.

---

### Option B: GitLab CI/CD with the in-cluster Kubernetes runner (recommended)

GitLab's counterpart to ARC is **GitLab Runner with the Kubernetes executor**. It runs each CI job as a temporary pod (image `python:3.10`) in the `gitlab-runner` namespace.

#### 1. Create a project runner in GitLab

1. In your working project, open **Settings > CI/CD > Runners** and select **New project runner**.
2. In **Tags**, enter `kubernetes`. The generated development pipeline only runs on runners that have this tag.
3. Select **Create runner** and copy the runner authentication token (`glrt-...`). You don't need to run the registration commands GitLab shows; the installer does that. Treat the token as a secret.

The staging and production pipelines have no tags and connect to a remote cluster over SSH. They run on GitLab's hosted runners. Check **Run untagged jobs** only if you also want this runner to run them.

#### 2. Install GitLab Runner in the cluster

Make sure `kubectl` points to the cluster and Helm is installed (`bash scripts/install_helm.sh` if needed). Then run:

```bash
./scripts/install_gitlab_runner.sh
```

Paste the `glrt-...` token when prompted; it isn't shown on screen. The installer:

- stores the token in the Kubernetes Secret `gitlab-runner-auth`, not in Helm values or the repository
- installs the official GitLab Runner Helm chart (version `0.94.3` by default) with the Kubernetes executor
- selects the job helper image to match the cluster node architecture (amd64 or arm64), so it works on Linux/WSL as well as Apple Silicon Macs

For self-managed GitLab, set the URL: `GITLAB_URL="https://gitlab.example.com" ./scripts/install_gitlab_runner.sh`. You can override the chart version, namespace, release name and Secret name with `GITLAB_RUNNER_CHART_VERSION`, `GITLAB_RUNNER_NAMESPACE`, `GITLAB_RUNNER_RELEASE` and `GITLAB_RUNNER_SECRET`. The token can also be given in `GITLAB_RUNNER_TOKEN`, but the prompt keeps it out of your shell history. Re-running the script updates the existing installation.

#### 3. Verify

```bash
kubectl get pods --namespace gitlab-runner
```

The `gitlab-runner-...` pod should be `Running`, and the runner should show as online (green) in GitLab under **Settings > CI/CD > Runners**. Job pods (`runner-...`) appear in the same namespace while a pipeline runs.

#### Optional: Run GitLab Runner locally with the Shell executor

Use this instead of the Kubernetes runner only if you want the jobs to run directly on your computer (Ubuntu/WSL).

##### 1. Install Python 3.8 (required before runner setup)

> **Why is this needed for GitLab and the Bitbucket development runner, but not hosted runners?**
> GitHub Actions and Bitbucket cloud steps use a separately provisioned Python environment/container. GitLab Runner and the Bitbucket development runner use the host's system Python; Ubuntu 24 ships with Python 3.12 by default. Since the generated pipelines use `kfp~=1.8.x`, Python 3.8 is required on those self-hosted runner machines.

```bash
sudo apt-get install software-properties-common -y
sudo add-apt-repository ppa:deadsnakes/ppa -y
sudo apt-get update
sudo apt-get install python3.8 python3.8-venv python3.8-distutils -y
python3.8 --version
```

##### 2. Install and register GitLab Runner

```bash
sudo curl -L --output /usr/local/bin/gitlab-runner \
  "https://s3.dualstack.us-east-1.amazonaws.com/gitlab-runner-downloads/latest/binaries/gitlab-runner-linux-amd64"
sudo chmod +x /usr/local/bin/gitlab-runner
gitlab-runner install --user-service --working-directory="$HOME"
```

Create a project runner as in step 1 above, using the tag `kubernetes`, and register it. When prompted for the executor, enter `shell`:

```bash
gitlab-runner register --url https://gitlab.com --token <RUNNER_AUTH_TOKEN>
```

Because background services often fail in WSL (`exit status 5`), run the runner in a terminal and leave it open while you want it to accept jobs:

```bash
gitlab-runner run
```

##### 3. Adapt the development pipeline

The Shell executor ignores `image:` and runs the jobs with your computer's Python, outside the cluster. In the working repository's `.gitlab-ci.yml` on the `development` branch, change the `default` and `variables` sections to:

```yaml
default:
  tags:
    - kubernetes
  before_script:
    - python3.8 -m venv venv
    - source venv/bin/activate
    - python -m pip install --upgrade pip
    - pip install -r requirements.txt

variables:
  KFP_ENDPOINT: http://localhost:8080
```

Keep the KFP port-forward from Step 2 running (`kubectl -n kubeflow port-forward svc/ml-pipeline-ui 8080:80`).

---

### Option C: For Bitbucket (Bitbucket Pipelines)

The generated Bitbucket pipeline uses a **self-hosted Linux Shell runner** for the `development` branch. The runner executes jobs on your Ubuntu/WSL machine; for a pipeline run to submit to local Kubeflow, that platform must already be running and reachable from the runner (for example, through the required `localhost:8080` port-forward). The `staging` and `production` branches use Bitbucket cloud runners and connect to a remote Kubeflow server through SSH.

1. In Bitbucket, open **Workspace settings → Pipelines → Workspace runners → Add runner**.
2. Choose **Linux Shell** and keep the labels `self.hosted` and `linux.shell`.
3. Download the runner archive. From the root directory of your cloned `oss-mlops-platform` repository, run the setup script and provide the archive path when prompted:
   ```bash
   bash tools/CLI-tool/bitbucket/install_local_runner.sh
   ```
   The script extracts the runner under `~/atlassian-bitbucket-pipelines-runner`. It checks for Python 3.8, which the generated `development` pipeline uses; install it first if it is missing.
4. Follow the runner wizard's instructions to start the runner from its extracted directory. Do not run it with `sudo`. Leave the runner process running while you want it to accept jobs; Bitbucket should show it as **ONLINE**.
5. Push a change to the `development` branch to run a pipeline on this machine. The runner is specific to Bitbucket and does not require installing a GitLab Runner.

If you are only testing the CLI tool's login or repository creation, you do not need to install or start a runner. The runner and Kubeflow are needed when you want to run the generated `development` pipeline.

The CLI tool creates configuration variables at workspace level. For remote `staging`/`production` pipelines, the required SSH variables are `REMOTE_CLUSTER_SSH_IP`, `REMOTE_CLUSTER_SSH_USERNAME`, and the secured, base64-encoded `REMOTE_CLUSTER_SSH_PRIVATE_KEY_B64`. The CLI tool sets these when given a private-key file path.

---

**Post setup**

![Tooling diagram](../resources/diagrams/toolingDiagram.png)

The repository and CI/CD pipelines look like this after the default configuration installation. The staging branch is identical to the production branch. The default files can be found and changed in [CLI-tool/files/](./files/) folder.

******

## Step 5: Starting runs on the ML-OPS platform instances 

To test the notebook-based pipelines: 
- Make a commit that modifies a file in the notebook folder on the choosen branch
- The pipeline will start by executing the notebook-based workflow

To test the source code-based pipelines:
- Make a commit in a scr folder that modifies Python files on the choosen branch
- The pipeline will start by executing the source code-based workflow


> If the change is made on the development branch, it will trigger a run on the local installation  
> If the change is on the staging or production branch, it will trigger a run on the full installation

If everything is in order, pushing a commit starts the pipeline configured for that platform and branch. On GitHub and GitLab, `development` runs on the in-cluster runner (ARC or the GitLab Kubernetes runner) unless you switched to a local runner. For Bitbucket, `development` uses the self-hosted runner; `staging` and `production` use Bitbucket cloud runners.

### Verifying the run and debugging

1. **Checking CI/CD UI:**

   - **GitHub Actions:** Open the working repository and click on the `Actions` tab. Find the latest run and check if it has started successfully. If the run failed, open it to check the logs and debug.

   - **GitLab CI/CD:** Open the working repository and click on `Build > Pipelines` from the left sidebar. Find the latest pipeline and check its status. If it failed, click into the job to view logs and debug.
   - **Bitbucket Pipelines:** Open the repository's **Pipelines** page and inspect the latest run and its step logs.

   ![GitHub Actions tab](../resources/screenshots/GitHubActionSuccess.png)

2. **Checking Kubeflow Pipeline UI:**
    - Open the Kubeflow instance on [localhost:8080](http://localhost:8080/) (requires the port-forward from Step 2)
    - Navigate to the runs tab and find the pipeline run triggered by your latest commit
    - Monitor the execution and logs to confirm it is running as expected
  
   ![Kubeflow Pipeline UI](../resources/screenshots/succesfulRun.png)

3. **If the run hasn't started:**
    - Verify that the commit was pushed to the correct branch
    - Ensure the CI/CD workflow is configured correctly
    - Check the logs in the GitHub Actions / GitLab CI / Bitbucket Pipelines UI and Kubeflow UI for error messages
    - **GitHub with ARC:** a job waiting for a runner (*"Waiting for a runner to pick up this job"*) usually means that `runs-on` doesn't match the scale set name (`arc-mlops`), or that ARC is registered to a different repository/organization. Run `./scripts/test_arc_runner.sh` and check the listener logs: `kubectl logs -n arc-system -l app.kubernetes.io/component=runner-scale-set-listener`.
    - **GitLab Kubernetes runner:** a job stuck as *pending* usually means the runner has no `kubernetes` tag or is offline. Check `kubectl get pods -n gitlab-runner` and the runner logs: `kubectl logs -n gitlab-runner deploy/gitlab-runner`.
    - **Local runners:** Make sure the runner process (`./run.sh` or `gitlab-runner run`) and the KFP port-forward are still running.
    - **Bitbucket development only:** Make sure the self-hosted runner process is running and shows as **ONLINE** in Workspace settings → Pipelines → Workspace runners

### Possible problems

**Jobs on an in-cluster runner can't connect to Kubeflow:** the in-cluster address only works with the Standalone KFP deployment options (3–6). Check that the service exists with `kubectl get svc ml-pipeline -n kubeflow`.

**The run fails at the deploy-model step because the `wine-quality` inference service already exists:** the source code-based pipeline updates an existing service automatically. For the notebook-based pipeline, delete the old service first:

```bash
kubectl delete inferenceservice wine-quality -n kserve-inference
```

**GitLab CI/CD with the local Shell executor:** If the runner fails with `externally-managed-environment` when installing pip packages, it means Python 3.8 was not installed before registering the runner, or the pipeline doesn't use the virtual environment. Complete the steps in [the optional local GitLab runner setup](#optional-run-gitlab-runner-locally-with-the-shell-executor).
