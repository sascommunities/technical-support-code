#!/bin/bash
# This script captures information from Kubernetes cluster with a Viya 4 deployment.
# Date: 24DEC2026
#
# Copyright © 2023, SAS Institute Inc., Cary, NC, USA.  All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
version='get-k8s-info v1.8.13'

# SAS INSTITUTE INC. IS PROVIDING YOU WITH THE COMPUTER SOFTWARE CODE INCLUDED WITH THIS AGREEMENT ("CODE") 
# ON AN "AS IS" BASIS, AND AUTHORIZES YOU TO USE THE CODE SUBJECT TO THE TERMS HEREOF. BY USING THE CODE, YOU 
# AGREE TO THESE TERMS. YOUR USE OF THE CODE IS AT YOUR OWN RISK. SAS INSTITUTE INC. MAKES NO REPRESENTATION 
# OR WARRANTY, EXPRESS OR IMPLIED, INCLUDING, BUT NOT LIMITED TO, WARRANTIES OF MERCHANTABILITY, FITNESS FOR 
# A PARTICULAR PURPOSE, NONINFRINGEMENT AND TITLE, WITH RESPECT TO THE CODE.
# 
# The Code is intended to be used solely as part of a product ("Software") you currently have licensed from 
# SAS Institute Inc. or one of its subsidiaries or authorized agents ("SAS"). The Code is designed to either 
# correct an error in the Software or to add functionality to the Software, but has not necessarily been tested. 
# Accordingly, SAS makes no representation or warranty that the Code will operate error-free. SAS is under no 
# obligation to maintain or support the Code.
# 
# Neither SAS nor its licensors shall be liable to you or any third party for any general, special, direct, 
# indirect, consequential, incidental or other damages whatsoever arising out of or related to your use or 
# inability to use the Code, even if SAS has been advised of the possibility of such damages.
#
# Except as otherwise provided above, the Code is governed by the same agreement that governs the Software. 
# If you do not have an existing agreement with SAS governing the Software, you may not use the Code.

# Initialize log file: a name of its own, so runs started at the same time don't share it, readable only by its owner.
# It starts in the temporary directory (else the home directory) and is moved next to the output file once its path is known.
# From a gki-container.sh, it is created in the working directory, the output directory mounted from the host.
logName="get-k8s-info_$(date +%Y%m%d_%H%M%S)_$$.log"
if [[ "${GKI_CONTAINER}" == 1 ]]; then logDirs=("$(pwd)"); else logDirs=("${TMPDIR:-/tmp}" "$HOME"); fi
logfile=''
for logDir in "${logDirs[@]}"; do
    if [[ -n "$logDir" ]] && (umask 077; touch "${logDir%/}/$logName") > /dev/null 2>&1; then logfile="${logDir%/}/$logName"; break; fi
done
if [[ -z "$logfile" ]]; then
    if [[ ${#logDirs[@]} -gt 1 ]]; then echo "ERROR: Unable to create log file in '${logDirs[0]}' or '${logDirs[1]}'."; else echo "ERROR: Unable to create log file in '${logDirs[0]}'."; fi
    exit 1
fi
echo -e "$version\n$(date)\n$(bash --version | head -1)\n$(uname -a)\nCommand: ${0} ${@}\n" > $logfile

# Check if we are running from a gki-container.sh
if [[ "${GKI_CONTAINER}" == 1 ]]; then
    isGkiContainer='true'
    echo "Running from gki-container" >> $logfile
    echo " > gki-container script version: $GKI_CONTAINER_VERSION" >> $logfile
    echo -e " > base image: $GKI_BASE_IMAGE\n" >> $logfile
else
    isGkiContainer='false'
fi

script=$(echo $0 | rev | cut -d '/' -f1 | rev)
function usage {
    echo Version: "$version"
    echo; echo "Usage: $script [OPTIONS]..."
    echo;
    echo "Capture information from a Viya 4 deployment."
    echo;
    echo "  -c|--case        (Optional) SAS Tech Support case number"
    echo "  -n|--namespaces  (Optional) Comma separated list of namespaces"
    echo "  -p|--deploypath  (Optional) Path of the viya \$deploy directory"
    echo "  -i|--tfvars      (Optional) Path of the terraform.tfvars file"
    echo "  -a|--ansiblevars (Optional) Path of the ansible-vars.yaml file"
    echo "  -o|--out         (Optional) Path where the .tgz file will be created. It can't be inside the \$deploy directory"
    echo "  -d|--disabletags (Optional) Disable specific debug tags. By default, all tags are enabled."
    echo "                              Available values are: 'backups', 'config', 'opensearch', 'performance, 'postgres' and 'rabbitmq'"
    echo "  -s|--sastsdrive  (Optional) Send the .tgz file to SASTSDrive through sftp."
    echo "                              Only use this option after you were authorized by Tech Support to send files to SASTSDrive for the case."
    echo "  -w|--workers     (Optional) Number of simultaneous "kubectl" commands that the script can execute in parallel."
    echo "                              If not specified, 5 workers are used by default."
    echo "  -u|--no-update   (Optional) Disable automatic update checks."
    echo;
    echo "Examples:"
    echo;
    echo "Run the script with no arguments for options to be prompted interactively"
    echo "  $ $script"
    echo;
    echo "You can also specify options in the command line"
    echo "  $ $script --case CS0001234 --namespace viya-prod --deploypath /home/user/viyadeployment --out /tmp"
    echo;
    echo "                                 By: Alexandre Gomes - Dec 24, 2026"
    echo "https://gitlab.sas.com/sbralg/tools-and-scripts/-/blob/main/get-k8s-info"
}
function version {
    echo "$version"
}

if type timeout > /dev/null 2>&1; then
    timeoutCmd='timeout'
else
    echo "DEBUG: 'timeout' command not available. Using custom timeout function" > $logfile
    timeoutCmd='gkiTimeout'

    function gkiTimeout {
        seconds=$1
        shift
        taskCmd=("$@")
        (
            "${taskCmd[@]}" &
            taskPid=$!
            trap -- '' SIGTERM
            (
                sleep $seconds
                kill -9 $taskPid 2> /dev/null
            ) &
            timeoutPid=$!
            wait $taskPid
            taskRc=$?
            if [[ $taskRc -eq 137 ]]; then taskRc=124; fi
            sleepPid=$(ps -o pid= --ppid $timeoutPid 2> /dev/null)
            kill -9 $sleepPid $timeoutPid 2> /dev/null
            return $taskRc
        )
    }
fi

outputFile=''; outputFileDone='false'
# Handle ctrl+c, a dropped session and kill (128 + signal number). With nohup, SIGHUP stays ignored
trap 'stopScript 130' SIGINT
trap 'stopScript 129' SIGHUP
trap 'stopScript 143' SIGTERM
function killDescendants {
    local pid
    for pid in $(ps -o pid= --ppid "$1" 2> /dev/null); do killDescendants "$pid"; kill "$pid" 2> /dev/null; done
}
function stopScript {
    # Nothing interrupts the clean up, not even a terminal that is gone
    trap '' SIGINT SIGHUP SIGTERM SIGPIPE USR1
    killDescendants $$ > /dev/null 2>&1
    cleanUp "$1"
}
function cleanUp() {
    tput cnorm
    tput smam
    if [ -f $logfile ]; then 
        if [[ $1 -eq 1 || $1 -gt 128 || -z $1 ]]; then
            if [[ $1 -gt 128 || -z $1 ]]; then echo -e "\nFATAL: The script was terminated unexpectedly." | tee -a $logfile; fi
            if [[ $isGkiContainer == 'false' ]]; then
                echo -e "\nScript log saved at: $logfile"
            else
                echo -e "\nScript log saved at: ${GKI_OUT_HOST_PATH}/${logfile##*/}"
            fi
        else rm -f $logfile; fi
    fi
    # Kill Subshells
    if [[ -d $TEMPDIR/.get-k8s-info ]]; then
        # Kill Workers
        for worker in $(seq 1 $WORKERS); do
            if [[ -f $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid ]]; then
                workerPid=$(cat $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid)
                jobs=$(ps -o pid= --ppid $workerPid 2> /dev/null)
                kill $jobs > /dev/null 2>&1
                kill $workerPid > /dev/null 2>&1
            fi
        done
        # Kill Task Manager
        if [[ -f $TEMPDIR/.get-k8s-info/taskmanager/pid ]]; then
            taskManagerPid=$(cat $TEMPDIR/.get-k8s-info/taskmanager/pid)
            kill $taskManagerPid > /dev/null 2>&1
        fi
        # Kill the deployment assets job
        if [[ -f $TEMPDIR/.get-k8s-info/assets.pid ]]; then
            assetsPid=$(cat $TEMPDIR/.get-k8s-info/assets.pid)
            jobs=$(ps -o pid= --ppid $assetsPid 2> /dev/null)
            kill $assetsPid > /dev/null 2>&1
            kill $jobs > /dev/null 2>&1
            wait $assetsPid 2> /dev/null
        fi
    fi
    if [[ -n "$diskWatcherPid" ]]; then kill "$diskWatcherPid" > /dev/null 2>&1; fi
    # An empty or incomplete output file must not be sent
    if [[ -n "$outputFile" && $outputFileDone == 'false' ]]; then rm -f "$outputFile"; fi
    rm -rf ${TEMPDIR:+"$TEMPDIR"} ${updatedScript:+"$updatedScript"} ${k8sApiResources:+"$k8sApiResources"}
    exit $1
}

# Initialize Variables
UPDATE=true
OPENSEARCH=true
PERFORMANCE=true
POSTGRES=true
RABBITMQ=true
CONFIG=true
BACKUPS=true
SASTSDRIVE=false
WORKERS=5

# Snapshot the arguments before the parsing loop shifts them away, so they can be passed to the new script after an update
originalArgs=("$@")

POSITIONAL_ARGS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    -h|--help|--usage)
      usage
      cleanUp 0
      ;;
    -v|--version)
      version
      cleanUp 0
      ;;
    -w|--workers)
      WORKERS="$2"
      shift # past argument
      shift # past value
      ;;
    -c|--case|-t|--track)
      CASENUMBER="$2"
      shift # past argument
      shift # past value
      ;;
    -n|--namespace|--namespaces)
      USER_NS="$2"
      # Validate the user provided namespace
      for ns in $(tr ',' ' ' <<< $USER_NS); do
        if ! echo $ns | grep -E '^[a-z0-9][-a-z0-9]*[a-z0-9]$' > /dev/null; then
            echo;echo "ERROR: Namespace '$ns' is invalid.";echo
            cleanUp 1
        fi
      done
      shift # past argument
      shift # past value
      ;;
    --debugtag|--debugtags)
      echo -e "WARNING: The '--debugtag' option is deprecated. All debug tags are already enabled by default.\n" | tee -a $logfile
      shift # past argument
      shift # past value
      ;;
    -d|--disabletag|--disabletags)
      TAGS=$(echo "$2" | tr '[:upper:]' '[:lower:]')
      if [[ $TAGS =~ 'postgres' ]]; then POSTGRES=false;fi
      if [[ $TAGS =~ 'rabbitmq' ]]; then RABBITMQ=false;fi
      if [[ $TAGS =~ 'config' || $TAGS =~ 'consul' ]]; then CONFIG=false;fi
      if [[ $TAGS =~ 'backup' ]]; then BACKUPS=false;fi
      if [[ $TAGS =~ 'performance' ]]; then PERFORMANCE=false;fi
      if [[ $TAGS =~ 'opensearch' ]]; then OPENSEARCH=false;fi
      shift # past argument
      shift # past value
      ;;
    -l|--log|--logs)
      echo -e "\nINFO: The '-l|--log|--logs' option is deprecated. All logs from all pods are collected by default." | tee -a $logfile
      shift # past argument
      shift # past value
      ;;
    -p|--deploypath)
      DEPLOYPATH="$2"
      shift # past argument
      shift # past value
      ;;
    -o|--out)
      OUTPATH="$2"
      shift # past argument
      shift # past value
      ;;
    -i|--tfvars)
      TFVARSFILE="$2"
      shift # past argument
      shift # past value
      ;;
    -a|--ansiblevars)
      ANSIBLEVARSFILE="$2"
      shift # past argument
      shift # past value
      ;;
    -s|--sastsdrive)
      $timeoutCmd 5 bash -c 'cat < /dev/null > /dev/tcp/sft.sas.com/22' > /dev/null 2>> $logfile
      if [ $? -ne 0 ]; then
          echo -e "WARNING: Connection to SASTSDrive not available. The script won't try to send the .tgz file to SASTSDrive.\n" | tee -a $logfile
      else SASTSDRIVE="true"; fi
      shift # past argument
      ;;
    -u|--no-update)
      UPDATE='false'
      shift # past argument
      ;;
    -*|--*)
      usage
      echo -e "\nERROR: Unknown option $1" | tee -a $logfile
      cleanUp 1
      ;;
    *)
      POSITIONAL_ARGS+=("$1") # save positional arg
      shift # past argument
      ;;
  esac
done

set -- "${POSITIONAL_ARGS[@]}" # restore positional parameters

if [[ $UPDATE == 'true' ]]; then
    # Check for updates
    latestVersion=$(curl -s https://raw.githubusercontent.com/sascommunities/technical-support-code/main/fact-gathering/get-k8s-info-vk/get-k8s-info.sh 2>> $logfile | grep '^version=' | cut -d "'" -f2)
    if [[ ! -z $latestVersion ]]; then
        if [[ $(cut -d 'v' -f2 <<< $latestVersion | tr -d '.') -gt $(version | cut -d 'v' -f2 | tr -d '.') ]]; then
            echo -e "\nWARNING: A new version is available! ($latestVersion). It is highly recommended to use the latest version." | tee -a $logfile
            scriptPath=$(dirname $(realpath -s $0))
            if [[ -w ${scriptPath}/${script} ]]; then
                echo;
                read -p "Do you want to update this script ($(version))? (y/n) " k
                echo "DEBUG: Wants to update? $k" >> $logfile
                if [ "$k" == 'y' ] || [ "$k" == 'Y' ] ; then
                    updatedScript=$(mktemp)
                    curl -s -o $updatedScript https://raw.githubusercontent.com/sascommunities/technical-support-code/main/fact-gathering/get-k8s-info-vk/get-k8s-info.sh >> $logfile 2>&1
                    if [[ $? -eq 0 ]]; then
                        scriptPath=$(dirname $(realpath -s $0))
                        if cp $updatedScript $scriptPath/$script > /dev/null 2>> $logfile; then echo -e "INFO: Script updated successfully. Restarting...\n";rm -f $updatedScript;$scriptPath/$script "${originalArgs[@]}";exit $?;else echo -e "ERROR: Script update failed!\n\nINFO: Update it manually from https://github.com/sascommunities/technical-support-code/tree/main/fact-gathering/get-k8s-info-vk" | tee -a $logfile;cleanUp 1;fi
                    else
                        echo -e "ERROR: Error while downloading the script!\n\nINFO: Update it manually from https://github.com/sascommunities/technical-support-code/tree/main/fact-gathering/get-k8s-info-vk" | tee -a $logfile
                        cleanUp 1
                    fi
                else
                    echo;
                fi
            else
                echo -e "WARNING: The current user doesn't have write permission to modify the script file '$scriptPath/$script'." | tee -a $logfile
                echo -e "\nINFO: Update the script manually from:\n  https://github.com/sascommunities/technical-support-code/tree/main/fact-gathering/get-k8s-info-vk \n" | tee -a $logfile
                read -p "Would you like to proceed with the outdated version of the script ($(version)) this time? (y/n) " k
                echo "DEBUG: Wants to continue outdated? $k" >> $logfile
                if [ "$k" != 'y' ] && [ "$k" != 'Y' ] ; then
                    cleanUp 1
                else
                    echo;
                fi
            fi
        fi
    else
        echo -e "\nINFO: Unable to check for the latest version of the script on GitHub. It is strongly recommended to use the most up-to-date version." | tee -a $logfile
        echo -e "\n  Before proceeding, please verify that this ($version) is the latest available version from:" | tee -a $logfile
        echo -e "    https://github.com/sascommunities/technical-support-code/tree/main/fact-gathering/get-k8s-info-vk \n" | tee -a $logfile
    fi
elif [[ $isGkiContainer == 'false' ]]; then
    echo "INFO: This script will not check for updates. Please verify that you're using the latest available version from:" | tee -a $logfile
    echo -e "\n  https://github.com/sascommunities/technical-support-code/tree/main/fact-gathering/get-k8s-info-vk \n" | tee -a $logfile
fi

# Check kubectl
if type kubectl > /dev/null 2>&1 && type oc > /dev/null 2>&1; then
    # Both clients are installed. Check if k8s is OpenShift.
    if oc version -o yaml 2>> $logfile | grep openshift > /dev/null; then
        KUBECTLCMD='oc'
    else
        KUBECTLCMD='kubectl'
    fi
elif type kubectl > /dev/null 2>&1; then
    KUBECTLCMD='kubectl'
elif type oc > /dev/null 2>&1; then
    KUBECTLCMD='oc'
else
    echo;echo "ERROR: Neither 'kubectl' or 'oc' are installed in PATH." | tee -a $logfile
    cleanUp 1
fi
k8sApiResources=$(mktemp)
if ! $KUBECTLCMD api-resources > $k8sApiResources 2>> $logfile; then
    $KUBECTLCMD api-resources > /dev/null
    echo -e "\nERROR: Error while executing '$KUBECTLCMD' commands. Make sure you're able to use '$KUBECTLCMD' against the kubernetes cluster before running this script." | tee -a $logfile
    cleanUp 1
fi

# Check if k8s is OpenShift
if grep project.openshift.io $k8sApiResources > /dev/null; then isOpenShift='true'
else isOpenShift='false';fi
echo "DEBUG: Is OpenShift? $isOpenShift" >> $logfile

# Check CASENUMBER
if [ -z $CASENUMBER ]; then 
    if [ $SASTSDRIVE == 'true' ]; then
        read -p " -> SAS Tech Support case number (required): " CASENUMBER
    else
        read -p " -> SAS Tech Support case number (leave blank if not known): " CASENUMBER
        if [ -z $CASENUMBER ]; then CASENUMBER=CS0000000; fi
    fi
fi
echo CASENUMBER: $CASENUMBER >> $logfile
if ! grep -E '^CS[0-9]{7}$' > /dev/null 2>> $logfile <<< $CASENUMBER; then
    echo "ERROR: Invalid case number. Expected format: CS1234567" | tee -a $logfile
    cleanUp 1
fi

# True if the path (resolved) is the $deploy directory or inside it
function isInsideDeployPath {
    if [[ "$DEPLOYPATH" == 'unavailable' || -z "$DEPLOYPATH" || -z "$1" ]]; then return 1; fi
    local path
    path=$(realpath "$1" 2> /dev/null) || path="$1"
    [[ "${path%/}/" == "${DEPLOYPATH%/}/"* ]]
}

# Check DEPLOYPATH
if [ -z $DEPLOYPATH ]; then 
    read -p " -> Specify the path of the viya \$deploy directory ($(pwd)): " DEPLOYPATH
    DEPLOYPATH="${DEPLOYPATH/#\~/$HOME}"
    if [ -z $DEPLOYPATH ]; then DEPLOYPATH=$(pwd); fi
fi
if [ "$DEPLOYPATH" != 'unavailable' ]; then
    DEPLOYPATH=$(realpath $DEPLOYPATH 2> /dev/null)
    displayDeployPath="${GKI_DEPLOY_HOST_PATH:-$DEPLOYPATH}"
    # Exit if deployment assets are not found
    if [[ ! -d $DEPLOYPATH/site-config || ! -f $DEPLOYPATH/kustomization.yaml ]]; then 
        echo ERROR: Deployment assets were not found inside the provided \$deploy path: $(echo -e "site-config/\nkustomization.yaml" | grep -E -v $(ls $DEPLOYPATH 2>> $logfile | grep "^site-config$\|^kustomization.yaml$" | tr '\n' '\|')^dummy$)  | tee -a $logfile
        echo -e "\nTo debug some issues, SAS Tech Support requires information collected from files within the \$deploy directory.\nIf you are unable to access the \$deploy directory at the moment, run the script again with '--deploypath unavailable'" | tee -a $logfile
        cleanUp 1
    fi
else
    echo "WARNING: --deploypath set as 'unavailable'. Please note that SAS Tech Support may still require and request information from the \$deploy directory" | tee -a $logfile
fi
if [ "$DEPLOYPATH" != 'unavailable' ]; then
    echo DEPLOYPATH: "$displayDeployPath" >> $logfile
else
    echo DEPLOYPATH: unavailable >> $logfile
fi

namespaces=('kube-system')
# Look for Viya namespaces
echo 'DEBUG: Looking for Viya namespaces' >> $logfile
viyans=($(echo $($KUBECTLCMD get cm --all-namespaces 2>> $logfile | grep sas-deployment-metadata | awk '{print $1}') $($KUBECTLCMD get sasdeployment --all-namespaces --no-headers 2>> $logfile | awk '{print $1}') | tr ' ' '\n' | sort | uniq ))
if [ ${#viyans[@]} -gt 0 ]; then echo -e "VIYA_NS: ${viyans[@]}" >> $logfile; fi
if [ -z $USER_NS ]; then 
    if [ ${#viyans[@]} -gt 0 ]; then
        nsCount=0
        if [ ${#viyans[@]} -gt 1 ]; then
            echo -e '\nNamespaces with a Viya deployment:\n' | tee -a $logfile
            for ns in "${viyans[@]}"; do 
                echo "[$nsCount] ${viyans[$nsCount]}" | tee -a $logfile
                nsCount=$[ $nsCount + 1 ]
            done
            echo;read -p " -> Select the namespace where the information should be collected from: " nsCount
            if [ ! ${viyans[$nsCount]} ]; then
                echo -e "\nERROR: Option '$nsCount' invalid." | tee -a $logfile
                cleanUp 1
            fi
        fi
        USER_NS=${viyans[$nsCount]}
        echo -e "USER_NS: $USER_NS" >> $logfile
        namespaces+=($USER_NS)
    else
        echo "WARNING: A namespace was not provided and no Viya deployment was found in any namespace of the current kubernetes cluster. Is the KUBECONFIG file correct?" | tee -a $logfile
        echo "WARNING: The script will continue collecting information from Viya related namespaces" | tee -a $logfile
    fi
else
    echo -e "USER_NS: $USER_NS" >> $logfile
    hasViya=false
    for ns in $(echo $USER_NS | tr ',' ' '); do
        if $KUBECTLCMD get ns > /dev/null 2>&1; then
            validateNsWith='namespace'
        elif [[ $isOpenShift == 'true' ]]; then
            if $KUBECTLCMD get project > /dev/null 2>&1; then
                validateNsWith='project'
            fi
        else
            validateNsWith='none'
            echo "WARNING: Unable to check if the provided namespaces exist or not." | tee -a $logfile
        fi
        if [[ $validateNsWith != 'none' ]]; then
            if [ ! $($KUBECTLCMD get $validateNsWith --no-headers | awk '{print $1}' | grep -E "^$ns$") ]; then
                echo -e "\nERROR: Namespace '$ns' doesn't exist" | tee -a $logfile
                cleanUp 1
            fi
        fi
        if [[ " ${viyans[*]} " =~ " ${ns} " ]]; then hasViya=true
        elif ( $KUBECTLCMD -n ${ns} get cm 2>> $logfile | grep sas-deployment-metadata > /dev/null ) || [[ $($KUBECTLCMD -n ${ns} get sasdeployment 2> /dev/null | wc -l) -gt 0 ]]; then 
            hasViya=true
            viyans+=($ns)
        fi
        if [[ ! " ${namespaces[*]} " =~ " ${ns} " ]]; then namespaces+=($ns); fi
    done
    if [ $hasViya == false ]; then
        echo "WARNING: No Viya deployments were found in any of the namespaces provided" | tee -a $logfile
        echo "WARNING: The script will continue capturing information from the namespaces provided and Viya related namespaces" | tee -a $logfile
    fi
fi

# Check if an IaC Github Project was used
if [ -z $TFVARSFILE ]; then 
    if $KUBECTLCMD -n kube-system get cm sas-iac-buildinfo > /dev/null 2>&1; then
        if [[ "${isGkiContainer}" == 'false' ]]; then
            echo "INFO: This infrastructure was created with a viya4-iac project." | tee -a $logfile
            read -p " -> Path of its terraform.tfvars file (leave blank if not known): " TFVARSFILE
            echo "DEBUG: The IaC was used. User provided: $TFVARSFILE" >> $logfile
            TFVARSFILE="${TFVARSFILE/#\~/$HOME}"
        else
            gkiContainerMissingIaC='true'
        fi
    fi
fi
if [ ! -z $TFVARSFILE ]; then
    if [[ $TFVARSFILE != 'unavailable' ]]; then
        TFVARSFILE=$(realpath $TFVARSFILE 2> /dev/null)
        if [ -d $TFVARSFILE ]; then TFVARSFILE="$TFVARSFILE/terraform.tfvars";fi
        displayTfvarsPath="${GKI_TFVARS_HOST_PATH:-$TFVARSFILE}"
        if [ ! -f $TFVARSFILE ]; then
            echo "ERROR: --tfvars file '$displayTfvarsPath' doesn't exist" | tee -a $logfile
            cleanUp 1
        elif [ $(grep -c '"outputs": {' $TFVARSFILE) -gt 0 ]; then
            echo "ERROR: The '$displayTfvarsPath' file specified appears to be a .tfstate file. Please provide the correct path to a .tfvars file instead." | tee -a $logfile
            cleanUp 1
        fi
        echo TFVARSFILE: "$displayTfvarsPath" >> $logfile
    else
        echo TFVARSFILE: unavailable >> $logfile
        TFVARSFILE=''
    fi
fi

# Check if the viya4-deployment project was used
ANSIBLEVARSFILES=()
if [ -z $ANSIBLEVARSFILE ]; then
    for ns in $(echo $USER_NS | tr ',' ' '); do
        # The file of a namespace isn't the one of the next namespace
        ANSIBLEVARSFILE=''
        if $KUBECTLCMD -n $ns get cm sas-deployment-buildinfo > /dev/null 2>&1; then
            if [[ "${isGkiContainer}" == 'false' ]]; then
                echo "INFO: Namespace '$ns' was deployed with the viya4-deployment project." | tee -a $logfile
                read -p " -> Path of its ansible-vars.yaml file (leave blank if not known): " ANSIBLEVARSFILE
                echo "DEBUG: The DaC was used. User provided: $ANSIBLEVARSFILE" >> $logfile
                ANSIBLEVARSFILE="${ANSIBLEVARSFILE/#\~/$HOME}"
            else
                gkiContainerMissingDaC='true'
            fi
        fi
        if [ ! -z $ANSIBLEVARSFILE ]; then 
            ANSIBLEVARSFILE=$(realpath $ANSIBLEVARSFILE 2> /dev/null)
            if [ -d $ANSIBLEVARSFILE ]; then
                if [ -f "$ANSIBLEVARSFILE/ansible-vars.yaml" ]; then
                    ANSIBLEVARSFILE="$ANSIBLEVARSFILE/ansible-vars.yaml"
                elif [ -f "$ANSIBLEVARSFILE/ansible-vars-iac.yaml" ]; then
                    ANSIBLEVARSFILE="$ANSIBLEVARSFILE/ansible-vars-iac.yaml"
                else
                    echo "ERROR: ansible-vars.yaml file not found in the '$ANSIBLEVARSFILE' directory" | tee -a $logfile
                    cleanUp 1
                fi
            fi
            if [ ! -f $ANSIBLEVARSFILE ]; then
                echo "ERROR: File '$ANSIBLEVARSFILE' doesn't exist" | tee -a $logfile
                cleanUp 1
            else
                ANSIBLEVARSFILES+=("$ANSIBLEVARSFILE"$'\x1F'"$ns")
            fi
        fi
    done
elif [[ $ANSIBLEVARSFILE != 'unavailable' ]]; then
    ANSIBLEVARSFILE=$(realpath $ANSIBLEVARSFILE 2> /dev/null)
    if [ -d $ANSIBLEVARSFILE ]; then 
        if [ -f "$ANSIBLEVARSFILE/ansible-vars.yaml" ]; then
            ANSIBLEVARSFILE="$ANSIBLEVARSFILE/ansible-vars.yaml"
        elif [ -f "$ANSIBLEVARSFILE/ansible-vars-iac.yaml" ]; then
            ANSIBLEVARSFILE="$ANSIBLEVARSFILE/ansible-vars-iac.yaml"
        else
            echo "ERROR: ansible-vars.yaml file not found in the '$ANSIBLEVARSFILE' directory" | tee -a $logfile
            cleanUp 1
        fi
    fi
    displayAnsiblevarsPath="${GKI_ANSIBLE_HOST_PATH:-$ANSIBLEVARSFILE}"
    if [ ! -f $ANSIBLEVARSFILE ]; then
        echo "ERROR: File '$displayAnsiblevarsPath' doesn't exist" | tee -a $logfile
        cleanUp 1
    else
        # include dac namespace
        dacns=$(grep '^NAMESPACE: ' $ANSIBLEVARSFILE 2>> $logfile | cut -d ' ' -f2)
        # Validate dac namespace
        if echo $dacns | grep -E '^[a-z0-9][-a-z0-9]*[a-z0-9]$' > /dev/null; then
            if [[ ! " ${viyans[*]} " =~ " $dacns " ]]; then
                viyans+=($dacns)
            fi
        else
            dacns='none'
        fi
        ANSIBLEVARSFILES+=("$ANSIBLEVARSFILE"$'\x1F'"$dacns")
    fi
fi
if [ "$ANSIBLEVARSFILE" = 'unavailable' ]; then
    echo 'ANSIBLEVARSFILES: unavailable' >> $logfile
elif [ ${#ANSIBLEVARSFILES[@]} -gt 0 ]; then
    if [[ "${isGkiContainer}" == 'false' ]]; then
        echo "ANSIBLEVARSFILES: ${ANSIBLEVARSFILES[*]}" >> $logfile
    else
        echo "ANSIBLEVARSFILES: $displayAnsiblevarsPath $dacns" >> $logfile
    fi
fi

# Check if running from a gki-container.sh and either IaC or DaC files were not provided
if [[ "${gkiContainerMissingIaC}" == 'true' || "${gkiContainerMissingDaC}" == 'true' ]]; then
    # Pick the message + matching restart exit code for whichever files are missing
    if [[ "${gkiContainerMissingIaC}" == 'true' && "${gkiContainerMissingDaC}" == 'true' ]]; then
        missingMsg='the terraform.tfvars (viya4-iac) and ansible-vars.yaml (viya4-deployment) files were'
        missingLead='These files are'
        missingRef='them'
        restartCode=5
    elif [[ "${gkiContainerMissingIaC}" == 'true' ]]; then
        missingMsg='the terraform.tfvars (viya4-iac) file was'
        missingLead='This file is'
        missingRef='it'
        restartCode=3
    else
        missingMsg='the ansible-vars.yaml (viya4-deployment) file was'
        missingLead='This file is'
        missingRef='it'
        restartCode=4
    fi

    unset k
    echo "WARNING: $missingMsg not provided to the gki-container.sh script." >> $logfile
    read -p " -> ${missingLead} usually useful to understand how the environment was deployed. Do you want to restart the container to specify ${missingRef}? (y/n) " k
    echo "DEBUG: Wants to restart and provide IaC / DaC files? $k" >> $logfile
    if [ "$k" == 'y' ] || [ "$k" == 'Y' ]; then
        cleanUp $restartCode
    fi
fi

# Returns 0 if the provided path is the $deploy directory or one of its subdirectories
# Check OUTPATH
defaultOutPath=$(pwd)
if isInsideDeployPath "$defaultOutPath"; then defaultOutPath=$HOME; fi
outPathPrompted='false'
while true; do
    if [ -z $OUTPATH ]; then
        outPathPrompted='true'
        read -p " -> Specify the path where the script output file will be saved ($defaultOutPath): " OUTPATH
        OUTPATH="${OUTPATH/#\~/$HOME}"
        if [ -z $OUTPATH ]; then OUTPATH=$defaultOutPath; fi
    fi
    OUTPATH=$(realpath $OUTPATH 2> /dev/null)
    displayOutPath="${GKI_OUT_HOST_PATH:-$OUTPATH}"
    # The output path can't be inside the $deploy directory
    if isInsideDeployPath "$OUTPATH" || [[ $isGkiContainer == 'true' && -n "$GKI_OUT_HOST_PATH" && -n "$GKI_DEPLOY_HOST_PATH" && "${GKI_OUT_HOST_PATH%/}/" == "${GKI_DEPLOY_HOST_PATH%/}/"* ]]; then
        echo "ERROR: The output path '$displayOutPath' can't be inside the \$deploy directory '$displayDeployPath'." | tee -a $logfile
        if [[ $outPathPrompted == 'true' ]]; then
            OUTPATH=''
            continue
        fi
        echo "Run the script again specifying a different path with the '--out' option." | tee -a $logfile
        cleanUp 1
    fi
    break
done
echo OUTPATH: "$displayOutPath" >> $logfile
if [ ! -d $OUTPATH ]; then 
    echo "ERROR: Output path '$displayOutPath' doesn't exist" | tee -a $logfile
    cleanUp 1
else
    outputFileName="${CASENUMBER}_$(date +"%Y%m%d_%H%M%S").tgz"
    outputFile="$OUTPATH/$outputFileName"
    touch $outputFile 2>> $logfile
    if [ $? -ne 0 ]; then
        echo "ERROR: Unable to write output file '$displayOutPath/$outputFileName'." | tee -a $logfile
        cleanUp 1
    fi
    # Move the log file next to the output file
    if [[ $isGkiContainer == 'false' && "${logfile%/*}" != "$OUTPATH" ]]; then
        if mv -f "$logfile" "$OUTPATH/$logName" 2> /dev/null; then
            logfile="$OUTPATH/$logName"
        fi
    fi
fi
# Redact non-empty string values of JSON keys whose name ends with a sensitive word, keeping the rest of the line.
# The second expression handles escaped JSON embedded in a string (\"key\":\"value\").
jsonSensitiveSed=(
    -e 's/("[^"\\]*(secret|password|passwd|pwd|token|credentials?)(key|value)?"[[:space:]]*:[[:space:]]*")([^"\\]|\\.)+"/\1{{ sensitive data removed }}"/gI'
    -e 's/(\\"[^"\\]*(secret|password|passwd|pwd|token|credentials?)(key|value)?\\"[[:space:]]*:[[:space:]]*\\")([^"\\]|\\[^"])+\\"/\1{{ sensitive data removed }}\\"/gI'
)
# Redact credentials embedded in values, such as connection strings (password=..., pwd=...), URLs (://user:password@host)
# and Oracle JDBC URLs (jdbc:oracle:thin:user/password@host)
embeddedCredSed=(
    -e "s/(^|[^[:alnum:]_])(password|passwd|pwd|pw)([[:space:]]*=[[:space:]]*)(\"[^\"]*\"|'[^']*'|[^&;[:space:]\"']+)/\\1\\2\\3{{ sensitive data removed }}/gI"
    -e 's#(://[^/@[:space:]:]+:)[^/@[:space:]]+@#\1{{ sensitive data removed }}@#g'
    -e 's#(jdbc:oracle:[[:alnum:]]+:[^/@:[:space:]"]+/)[^@[:space:]"]+@#\1{{ sensitive data removed }}@#gI'
)
function redactEmbeddedCredentials {
    local lowerLine="${1,,}"
    if [[ "${lowerLine}" =~ (password|passwd|pwd|pw)[[:space:]]*= || "${1}" =~ ://[^/@[:space:]:]+:[^/@[:space:]]+@ || "${lowerLine}" == *jdbc:oracle:* ]]; then
        sed -E "${embeddedCredSed[@]}" <<< "${1}"
    else
        printf '%s\n' "${1}"
    fi
}
# Redact a line from a .properties or .env file from the deployment assets
# Uses the globals propSkip (state of multi-line values being removed) and propFileIsSecret (file feeds a Secret)
function redactPropertiesLine {
    local p="$1" prefix key sep value bareValue lowerValue upperKey redact='false'
    # Skip the remaining lines of a multi-line value that was redacted
    if [[ $propSkip == 'certificate' ]]; then
        if [[ "${p}" == *'-----END'* ]]; then propSkip='false'; fi
        return
    elif [[ $propSkip == 'continuation' ]]; then
        if [[ "${p}" != *'\' ]]; then propSkip='false'; fi
        return
    fi
    # [# ][export ]KEY=value | KEY = value | KEY: value
    if [[ "${p}" =~ ^([[:space:]]*#?[[:space:]]*(export[[:space:]]+)?)([A-Za-z0-9_.-]+)([[:space:]]*[=:][[:space:]]*)(.*)$ ]]; then
        prefix="${BASH_REMATCH[1]}"; key="${BASH_REMATCH[3]}"; sep="${BASH_REMATCH[4]}"; value="${BASH_REMATCH[5]}"
        bareValue="${value%\\}"; bareValue="${bareValue#[\"\']}"; bareValue="${bareValue%[\"\']}"
        lowerValue="${bareValue,,}"
        upperKey="${key^^}"
        # Empty values, variable references and booleans can't hold secrets
        if [[ -z "${bareValue}" || "${bareValue}" =~ ^\$\{[A-Za-z0-9_]+\}$ || "${lowerValue}" =~ ^(true|false|yes|no|y|n)$ ]]; then
            redact='false'
        elif [[ $propFileIsSecret == 'true' || "${value}" == *'-----BEGIN'* ]]; then
            redact='true'
        # Keys that hold the name of a Kubernetes Secret or a setting, not a secret
        elif [[ "${upperKey}" =~ (${rsdNameKeys})$ ]]; then
            redact='false'
        elif [[ "${upperKey}" =~ PASS|PWD|SECRET|TOKEN|CREDENTIAL|USER_INFO ]]; then
            redact='true'
        # Private keys provided inline instead of as a path
        elif [[ "${upperKey}" =~ (^|_)(PRIVATE_|PRIV_)?KEY$ && "${bareValue}" != /* ]]; then
            redact='true'
        fi
        if [[ $redact == 'true' ]]; then
            printf '%s%s%s%s\n' "${prefix}" "${key}" "${sep}" '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
            if [[ "${value}" == *'-----BEGIN'* && "${value}" != *'-----END'* ]]; then
                propSkip='certificate'
            elif [[ "${value}" == *'\' ]]; then
                propSkip='continuation'
            fi
            return
        fi
    fi
    redactEmbeddedCredentials "${p}" >> "$rsdOut" 2>> $logfile
}
# Redact the values of 'literals' items inside the 'secretGenerator' section of a kustomization file,
# including commented-out lines, keeping the key names. 'envs' and 'files' items are kept.
function redactSecretGeneratorLiterals {
    local line inGen='false' inLit='false'
    while IFS="" read -r line || [ -n "$line" ]; do
        # Top-level key (or a commented-out top-level kustomization field)
        if [[ "${line}" =~ ^[A-Za-z][A-Za-z0-9_]*: || "${line}" =~ ^#[[:space:]]*(resources|components|patches|patchesStrategicMerge|patchesJson6902|transformers|generators|configMapGenerator|secretGenerator|generatorOptions|namespace|namePrefix|nameSuffix|commonLabels|labels|commonAnnotations|images|replacements|vars|crds|configurations|openapi|buildMetadata|replicas|sortOptions|validators|helmCharts|helmGlobals|apiVersion|kind): ]]; then
            inLit='false'
            if [[ "${line}" =~ ^#?[[:space:]]*secretGenerator: ]]; then inGen='true'; else inGen='false'; fi
        elif [[ $inGen == 'true' ]]; then
            if [[ "${line}" =~ ^[[:space:]#]*(-[[:space:]]+)?(name|behavior|envs|env|files|literals|options|type|namespace|immutable|labels|annotations|disableNameSuffixHash|kvSources): ]]; then
                # Key of a generator
                if [[ "${BASH_REMATCH[2]}" == 'literals' ]]; then inLit='true'; else inLit='false'; fi
            elif [[ $inLit == 'true' && "${line}" =~ ^([[:space:]#]*-[[:space:]]*)([\"\']?)([^=]+=) ]]; then
                printf '%s%s%s%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" '{{ sensitive data removed }}' "${BASH_REMATCH[2]}"
                continue
            fi
        fi
        printf '%s\n' "${line}"
    done < $file > $file.parsed 2>> $logfile
    mv -f $file.parsed $file 2>> $logfile
}
# Print a YAML 'key: value' line with its value replaced by a quoted placeholder, keeping the file valid YAML,
# and set yamlSkip to the column of the key, so yamlSkipValueLine removes the rest of a multi-line value
function yamlRedactValue {
    local p="$1" prefix key
    [[ "${p}" =~ ^([[:space:]#]*(-[[:space:]]+)*) ]]; prefix="${BASH_REMATCH[1]}"
    key="${p:${#prefix}}"
    if [[ "${key}" =~ ^(\"([^\"\\]|\\.)*\"|\'([^\']|\'\')*\')[[:space:]]*: ]]; then
        key="${BASH_REMATCH[1]}"
    else
        key="${key%%:*}"
    fi
    # Same line ending as the line (CRLF files stay CRLF)
    printf "%s%s: '%s'%s\n" "${prefix}" "${key}" '{{ sensitive data removed }}' "$( [[ "${p}" == *$'\r' ]] && printf '\r')" >> "$rsdOut" 2>> $logfile
    yamlSkip=${#prefix}
}
# Returns 0 (skip) for the remaining lines of a YAML value removed by yamlRedactValue: blank lines and lines
# indented deeper than its key
function yamlSkipValueLine {
    local p="$1" indent
    if [[ $yamlSkip -lt 0 ]]; then return 1; fi
    indent="${p%%[! ]*}"
    if [[ -z "${p//[[:space:]]/}" || ${#indent} -gt $yamlSkip ]]; then return 0; fi
    yamlSkip=-1
    return 1
}
# --- SASDeployment userContent ---------------------------------------------------------------------------------------
# spec.userContent.files of a SASDeployment holds a copy of the files from the $deploy directory. Instead of redacting
# that text where it is, each file is extracted by kubectl (no YAML parsing of our own), checked (YAML syntax and
# duplicate keys), redacted by the same rules as the deployment assets and written back as a new userContent block.
# Files that aren't collected as deployment assets (certificates, keys, sssd.conf, README...) only keep their names.
# Working directory: $TEMPDIR/.get-k8s-info/usercontent (unredacted data, removed before the output file is created)
#   <set>/source               namespace or asset file the set comes from
#   <set>/objects              names of the SASDeployment objects found
#   <set>/error                kubectl errors
#   <set>/crfindings           checks of the SASDeployment file itself (asset sets only)
#   <set>/obj/<name>/keys      file names, as Go quoted strings (line <n> describes file <n>)
#   <set>/obj/<name>/key/<n>   file name
#   <set>/obj/<name>/raw/<n>   original content
#   <set>/obj/<name>/warn/<n>  findings of the YAML checks
#   <set>/obj/<name>/collected list of <n> collected as deployment assets
#   <set>/obj/<name>/assets/<file name>  copy redacted by removeSensitiveData
#   <set>/obj/<name>/block.yaml|block.json|block.describe  new userContent blocks
# Sets: cluster/<namespace> (kubectl get sasdeployments) and asset/<id> (SASDeployment files from the assets)
ucTemplate='{{define "f"}}{{if eq .kind "SASDeployment"}}{{.metadata.name}}{{"\t#\n"}}{{$n := .metadata.name}}{{if .spec}}{{if .spec.userContent}}{{range $k, $v := .spec.userContent.files}}{{$n}}{{"\t"}}{{printf "%q" $k}}{{"\t"}}{{printf "%q" (printf "%v" $v)}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}{{end}}{{if .items}}{{range .items}}{{template "f" .}}{{end}}{{else}}{{template "f" .}}{{end}}'
# Cache keys (cksum) of the files checked by ucYamlCheck
declare -gA ucSumOf
function ucInit {
    ucRoot="$TEMPDIR/.get-k8s-info/usercontent"
    if [[ -n "$ucParser" && -d "$ucRoot" ]]; then return; fi
    ucSumOf=()
    mkdir -p "$ucRoot/checks" "$ucRoot/kcache" 2>> $logfile
    # kubeconfig pointing to an unreachable server, used to run kubectl only as a YAML parser
    printf '%s\n' 'apiVersion: v1' 'kind: Config' 'clusters: [{name: none, cluster: {server: "http://127.0.0.1:1"}}]' \
        'users: [{name: none, user: {}}]' 'contexts: [{name: none, context: {cluster: none, user: none}}]' 'current-context: none' > "$ucRoot/kubeconfig.$BASHPID"
    mv -f "$ucRoot/kubeconfig.$BASHPID" "$ucRoot/kubeconfig" 2>> $logfile
    ucParser="$($KUBECTLCMD version --client -o yaml 2> /dev/null | awk '/gitVersion:/ {print $2; exit}')"
    ucParser="$KUBECTLCMD ${ucParser:-(unknown version)}"
}
# Decode a Go quoted string (printf "%q")
function ucDecode {
    local s="${1:1:${#1}-2}"
    s="${s//\\\"/\"}"
    LC_ALL=C.UTF-8 printf '%b' "$s" 2> /dev/null
}
function ucSetId {
    printf '%s' "$1" | cksum | cut -d ' ' -f1
}
# Deployment assets collected (and redacted) by get-k8s-info
# $1: path starting with ./  $2: type as printed by find -printf %y (f: file, l: link, d: directory), default: f
function isCollectedAssetPath {
    local p="$1" t="${2:-f}" n="${1##*/}"
    if [[ "$p" == */.get-k8s-info.tmp.* || "$p" == *sas-bases* || $t == 'd' ]]; then return 1; fi
    if [[ "$n" == *.yaml || "$n" == *.yml ]]; then return 0; fi
    if [[ $t != 'f' ]]; then return 1; fi
    if [[ ( "$p" == *sas-risk* && "$n" == *.env ) ||
          ( "$p" == *sas-aml-provisioning-job* && "$n" == config.properties ) ||
          ( "$p" == *sas-watch-config* && ( "$n" == *.properties || "$n" == sas-watchlist-datastore-connection*.json ) ) ||
          ( "$p" == *sas-detection* && "$n" == configuration.env ) ||
          ( "$p" == *sas-rfc-solution-config* && "$n" == settings.properties ) ||
          ( "$p" == *sas-rfc-solution-workloads* && "$n" == *.properties ) ||
          ( "$p" == *sas-model-publish* && "$n" == *.env ) ]]; then
        return 0
    fi
    return 1
}
# Duplicate keys in block style YAML (flow style, e.g. {a: 1, a: 2}, isn't checked). Prints one finding per line.
# -i: several files, each finding starts with the position of its file in the arguments and a tab.
function ucDuplicateKeys {
    local idx=0
    if [[ "$1" == '-i' ]]; then idx=1; shift; fi
    LC_ALL=C awk -v idx=$idx '
    function push(col, item,   base) {
        base = (d > 0 ? (path[d] == "" ? "" : path[d] ".") last[d] : "")
        if (item && base != "") base = base "[]"
        d++; ind[d] = col; path[d] = base; last[d] = ""; sid[d] = ++scopes
    }
    function opens(v,   o, c) { o = gsub(/[\[{]/, "&", v); c = gsub(/[\]}]/, "&", v); return o > c }
    BEGIN { skip = -1 }
    FNR == 1 { d = 0; skip = -1; pre = ""; if (idx) for (a = 1; a < ARGC; a++) if (ARGV[a] == FILENAME) { pre = a "\t"; break } }
    /^---([ \t].*)?$/ || /^\.\.\.[ \t]*$/ { d = 0; skip = -1; next }
    {
        line = $0; sub(/\r$/, "", line)
        match(line, /^ */); n = RLENGTH; rest = substr(line, n + 1)
        if (skip >= 0) { if (rest == "" || n > skip) next; skip = -1 }
        if (rest == "" || rest ~ /^#/) next
        col = n; item = 0
        while (rest ~ /^-( |$)/) { item = 1; match(rest, /^- */); col += RLENGTH; rest = substr(rest, RLENGTH + 1) }
        if (rest == "") next
        q = substr(rest, 1, 1); key = ""; value = ""
        if (q == "\"" || q == "\047") {
            if (q == "\"") ok = match(rest, /^"([^"\\]|\\.)*"/); else ok = match(rest, /^\047([^\047]|\047\047)*\047/)
            if (!ok) { if (item) skip = col - 2; next }
            key = substr(rest, 2, RLENGTH - 2); after = substr(rest, RLENGTH + 1)
            if (!match(after, /^[ \t]*:([ \t]|$)/)) next
            value = substr(after, RLENGTH + 1)
        } else {
            if (q ~ /[|>]/) { if (item) skip = col - 2; next }
            if (q ~ /[\[{]/) { if (item && opens(rest)) skip = col - 2; next }
            if (q ~ /[]}#&*!%@`,?:]/) next
            p = index(rest, ": "); t = index(rest, ":\t")
            if (t > 0 && (p == 0 || t < p)) p = t
            if (p == 0 && rest ~ /:$/) p = length(rest)
            if (p == 0) next
            key = substr(rest, 1, p - 1)
            if (key ~ /[ \t]#/) next
            value = substr(rest, p + 2)
        }
        sub(/[ \t]+$/, "", key)
        if (key == "<<") next
        if (item) { while (d > 0 && ind[d] >= col) d--; push(col, 1) }
        else { while (d > 0 && ind[d] > col) d--; if (d == 0 || ind[d] < col) push(col, 0) }
        if ((sid[d], key) in seen)
            printf "%sDUPLICATE KEY: \"%s\" at line %d (already defined at line %d%s)\n", pre, key, FNR, seen[sid[d], key], (path[d] == "" ? "" : ", under " path[d])
        else seen[sid[d], key] = FNR
        last[d] = key
        # Values spanning several lines
        v = value; sub(/^[ \t]+/, "", v); sub(/[ \t]+#.*$/, "", v); sub(/^[&!][^ \t]*[ \t]*/, "", v)
        if (v ~ /^[|>]/) skip = col
        else if (v ~ /^"/ && !match(v, /^"([^"\\]|\\.)*"/)) skip = col
        else if (v ~ /^\047/ && !match(v, /^\047([^\047]|\047\047)*\047/)) skip = col
        else if (v ~ /^[\[{]/ && opens(v)) skip = col
    }' "$@"
}
# Run kubectl only as a parser: 'label --local' reads the objects of a file without contacting the cluster (the
# label is never applied) and prints them with a go-template. $1: file, $2: go-template
function ucKubectlParse {
    env -u HTTP_PROXY -u http_proxy -u HTTPS_PROXY -u https_proxy -u ALL_PROXY -u all_proxy NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 \
        $KUBECTLCMD --kubeconfig="$ucRoot/kubeconfig" --cache-dir="$ucRoot/kcache" --request-timeout=2s \
        label --local -f "$1" get-k8s-info=parsed -o go-template="$2"
}
# Wrap a YAML document ($2) in an object named $1 that kubectl can read. Indenting a document doesn't change its meaning.
# The wrapper adds 5 lines before the document.
function ucWrap {
    printf 'apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: %s\ndoc:\n' "$1"
    LC_ALL=C awk '{ print "  " $0 }' "$2"
}
# Patches of a document: "<name> <kind> <index> <patch>", kind being 'self' (the document is a list, e.g. a patch file),
# 'patch' (PatchTransformer), 'patches' or 'patchesJson6902' (kustomization). The patch is a Go quoted string.
ucPatchListTemplate='{{if $d.F}}{{if eq (printf "%T" $d.F) "[]interface {}"}}{{range $i, $p := $d.F}}{{if eq (printf "%T" $p) "map[string]interface {}"}}{{if $p.patch}}{{if eq (printf "%T" $p.patch) "string"}}{{$n}}{{"\tF\t"}}{{$i}}{{"\t"}}{{printf "%q" $p.patch}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}{{end}}{{end}}'
ucPatchTemplate='{{$n := .metadata.name}}{{$d := .doc}}{{$t := printf "%T" $d}}{{if eq $t "[]interface {}"}}{{$n}}{{"\tself\t0\t\"\"\n"}}{{else if eq $t "map[string]interface {}"}}{{if $d.patch}}{{if eq (printf "%T" $d.patch) "string"}}{{$n}}{{"\tpatch\t0\t"}}{{printf "%q" $d.patch}}{{"\n"}}{{end}}{{end}}'"${ucPatchListTemplate//F/patches}${ucPatchListTemplate//F/patchesJson6902}"'{{end}}'
# Items of a patch: "<name> <index> <type> "key"=<type>[=<value of op and path>]..." (one line per item)
ucPatchOpsTemplate='{{$n := .metadata.name}}{{$d := .doc}}{{$t := printf "%T" $d}}{{if eq $t "[]interface {}"}}{{range $i, $op := $d}}{{$n}}{{"\t"}}{{$i}}{{"\t"}}{{printf "%T" $op}}{{if eq (printf "%T" $op) "map[string]interface {}"}}{{range $k, $v := $op}}{{"\t"}}{{printf "%q" $k}}={{printf "%T" $v}}{{if eq $k "op" "path"}}={{printf "%q" (printf "%v" $v)}}{{end}}{{end}}{{end}}{{"\n"}}{{end}}{{end}}'
# Parse wrapped documents ($1/<id>.w) with a go-template ($2), appending the output to $3. All documents are parsed at
# once; when the YAML of one of them is invalid, the list is split in halves until the invalid documents are found
# and their errors are added to $4 ("<id><TAB><kubectl error>"). $5...: ids
function ucParseBatch {
    local dir="$1" tpl="$2" outFile="$3" errFile="$4" id half files=() err
    shift 4
    [[ $# -gt 0 ]] || return 0
    for id in "$@"; do files+=("$dir/$id.w"); done
    cat "${files[@]}" > "$dir/batch.yaml"
    if ucKubectlParse "$dir/batch.yaml" "$tpl" > "$dir/batch.out" 2> "$dir/batch.err"; then
        cat "$dir/batch.out" >> "$outFile"
        return 0
    fi
    err=$(grep -m1 -o 'error converting YAML to JSON: .*' "$dir/batch.err")
    # Not a YAML error (e.g. kubectl failed): nothing to look for
    if [[ -z "$err" ]]; then cat "$dir/batch.err" >> $logfile; return 0; fi
    if [[ $# -eq 1 ]]; then printf '%s\t%s\n' "$1" "$err" >> "$errFile"; return 0; fi
    half=$(( $# / 2 ))
    ucParseBatch "$dir" "$tpl" "$outFile" "$errFile" "${@:1:half}"
    ucParseBatch "$dir" "$tpl" "$outFile" "$errFile" "${@:half+1}"
}
# Placeholders like {{ STORAGE-CLASS }} that weren't replaced, outside comments. $1: file, $2: line reported by the parser
# (0: unknown). Prints "<line reported, at most the last line><TAB><line of the placeholder><TAB><placeholder>": the
# placeholder found on the reported line or up to 2 lines before it (the parser often reports the line after the
# problem, even past the end), or the first one of the file when the line is unknown.
function ucPlaceholder {
    LC_ALL=C awk -v L="$2" '
        { l = $0; sub(/\r$/, "", l); sub(/^[ \t]*#.*$/, "", l); sub(/[ \t]#.*$/, "", l) }
        match(l, /\{\{ *[A-Za-z0-9_.-]+ *\}\}/) {
            if (L > 0) found[NR] = substr(l, RSTART, RLENGTH)
            else if (pl == "") { pl = NR; ph = substr(l, RSTART, RLENGTH) }
        }
        END {
            c = (L > NR ? NR : L); if (c < 1) c = 1
            if (L > 0) for (i = c; i >= c - 2 && i >= 1; i--) if (i in found) { pl = i; ph = found[i]; break }
            print c "\t" pl "\t" ph
        }' "$1"
}
# Message of a YAML syntax error. $1: kubectl error, $2: text parsed, $3: lines added before the text (wrapper),
# $4: line number of the file for the line 0 of the text (empty: line numbers can't be shown), $5: e.g. ' in a patch'
function ucSyntaxMessage {
    local err="$1" text="$2" skip="$3" base="$4" where="$5" L=0 msg c pl ph at=''
    err="${err#error converting YAML to JSON: }"; err="${err#yaml: }"
    if [[ "$err" =~ ^line\ ([0-9]+):\ (.*)$ ]]; then
        L=$(( BASH_REMATCH[1] - skip )); msg="${BASH_REMATCH[2]}"
        if [[ $L -lt 1 ]]; then L=1; fi
    elif [[ "$err" == 'invalid map key: map['* ]]; then
        # e.g. 'key: {{ VARIABLE }}': YAML reads the placeholder as a map used as a key
        msg='invalid map key'
    else
        printf 'INVALID YAML SYNTAX (%s parser)%s: %s\n' "$ucParser" "$where" "$err"
        return
    fi
    IFS=$'\t' read -r c pl ph <<< "$(ucPlaceholder "$text" $L)"
    if [[ -n "$ph" ]]; then
        if [[ -n "$base" ]]; then at="line $(( pl + base )): "; fi
        if [[ $L -gt 0 && -n "$base" ]]; then msg="line $(( L + base )): $msg"; fi
        printf 'INVALID YAML SYNTAX (%s parser)%s: %sthe placeholder %s was not replaced (parser message: %s)\n' "$ucParser" "$where" "$at" "$ph" "$msg"
    elif [[ $L -eq 0 ]]; then
        printf 'INVALID YAML SYNTAX (%s parser)%s: invalid map key, probably a placeholder like {{ VARIABLE }} that was not replaced\n' "$ucParser" "$where"
    else
        if [[ -n "$base" ]]; then at="line $(( c + base )): "; fi
        printf 'INVALID YAML SYNTAX (%s parser)%s: %s%s\n' "$ucParser" "$where" "$at" "$msg"
    fi
}
# Checks of the patches of the documents parsed by ucYamlCheck ($1: its directory): JSON 6902 operations, YAML syntax
# and duplicate keys of embedded patches. kubectl parses the patches; awk only finds their line numbers.
# Adds "<file><TAB>2<TAB><patch><TAB><order><TAB><finding>" to $1/findings.
function ucPatchFindings {
    local dir="$1" name kind idx qpatch seq=0 id f c off v ln blk err msg kfiles=() pids=() lfiles=() lnames='' dfiles=() dnames=''
    local -A docOffset needKeys keyLine pFid pFile pBase pBlock pWhere pError
    while read -r f c off _; do docOffset[$f-$c]=$off; done < "$dir/chunks"
    # Lines of the 'patch' keys: "<id> <kind> <index> <line> <1 if block scalar>"
    while IFS=$'\t' read -r name kind idx qpatch; do
        id="${name#c}"
        if [[ "$kind" != 'self' && -n "${docOffset[$id]}" && -z "${needKeys[$id]}" ]]; then needKeys[$id]=1; kfiles+=("$dir/$id.yaml"); fi
    done < "$dir/patches"
    if [[ ${#kfiles[@]} -gt 0 ]]; then
        LC_ALL=C awk '
            function blk(s) { sub(/^[^:]*:[ \t]*/, "", s); return (s ~ /^[|>]/) ? 1 : 0 }
            FNR == 1 { id = FILENAME; sub(/^.*\//, "", id); sub(/\.yaml$/, "", id); top = ""; idx = -1; iind = -1 }
            /^[ \t]*(#|$)/ { next }
            /^[^ \t-]/ { top = $0; sub(/[ \t]*:.*$/, "", top); gsub(/["\047]/, "", top); idx = -1; iind = -1
                if (top == "patch") print id "\tpatch\t0\t" FNR "\t" blk($0)
                next }
            top == "patches" || top == "patchesJson6902" {
                match($0, /^ */); n = RLENGTH; rest = substr($0, n + 1)
                if (rest ~ /^-( |$)/ && (iind < 0 || n == iind)) {
                    if (iind < 0) iind = n
                    idx++; rest = substr(rest, 2); sub(/^ +/, "", rest)
                    if (rest ~ /^patch[ \t]*:/) print id "\t" top "\t" idx "\t" FNR "\t" blk(rest)
                } else if (iind >= 0 && n == iind + 2 && rest ~ /^patch[ \t]*:/) print id "\t" top "\t" idx "\t" FNR "\t" blk(rest)
            }' "${kfiles[@]}" > "$dir/keys"
        while IFS=$'\t' read -r id kind idx ln blk; do
            [[ -z "${keyLine[$id|$kind|$idx]}" ]] && keyLine[$id|$kind|$idx]="$ln $blk"
        done < "$dir/keys"
    fi
    : > "$dir/plist"
    while IFS=$'\t' read -r name kind idx qpatch; do
        id="${name#c}"; [[ -n "${docOffset[$id]}" ]] || continue
        seq=$((seq + 1)); pFid[$seq]="${id%-*}"; pids+=("p$seq")
        if [[ "$kind" == 'self' ]]; then
            pFile[$seq]="$dir/$id.yaml"; pBase[$seq]="${docOffset[$id]}"; pBlock[$seq]=1; pWhere[$seq]=''
        else
            pFile[$seq]="$dir/p$seq.txt"; ucDecode "$qpatch" > "${pFile[$seq]}"
            v="${keyLine[$id|$kind|$idx]}"
            if [[ -n "$v" ]]; then
                ln="${v% *}"; pBase[$seq]=$(( docOffset[$id] + ln )); pBlock[$seq]="${v#* }"; pWhere[$seq]="the patch at line $(( docOffset[$id] + ln ))"
            else
                pBase[$seq]=0; pBlock[$seq]=0; pWhere[$seq]="a patch"
            fi
        fi
        printf 'p%s\t%s\n' "$seq" "${pFile[$seq]}" >> "$dir/plist"
    done < "$dir/patches"
    [[ $seq -gt 0 ]] || return 0
    LC_ALL=C awk -F '\t' -v dir="$dir" '{
        out = dir "/" $1 ".w"
        printf "apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: %s\ndoc:\n", $1 > out
        while ((getline line < $2) > 0) print "  " line > out
        close($2); print "---" > out; close(out) }' "$dir/plist"
    : > "$dir/ops"; : > "$dir/errors2"
    ucParseBatch "$dir" "$ucPatchOpsTemplate" "$dir/ops" "$dir/errors2" "${pids[@]}"
    while IFS=$'\t' read -r id err; do
        idx="${id#p}"; pError[$idx]=1
        if [[ ${pBlock[$idx]} -eq 1 ]]; then
            msg=$(ucSyntaxMessage "$err" "${pFile[$idx]}" 5 "${pBase[$idx]}" ' in a patch')
        else
            msg=$(ucSyntaxMessage "$err" "${pFile[$idx]}" 5 '' " in ${pWhere[$idx]}")
        fi
        printf '%s\t2\t%s\t0\t%s\n' "${pFid[$idx]}" "$idx" "$msg" >> "$dir/findings"
    done < "$dir/errors2"
    # Meta data of the patches, line numbers of the items and their keys (block style patches only), duplicate keys
    # of embedded patches (patch files are checked as any other file)
    : > "$dir/pmeta"
    for (( idx = 1; idx <= seq; idx++ )); do
        [[ -n "${pError[$idx]}" ]] && continue
        printf '%s\t%s\t%s\t%s\t%s\n' "$idx" "${pFid[$idx]}" "${pBase[$idx]}" "${pBlock[$idx]}" "${pWhere[$idx]}" >> "$dir/pmeta"
        if [[ ${pBlock[$idx]} -eq 1 ]]; then lfiles+=("${pFile[$idx]}"); lnames="$lnames $idx"; fi
        if [[ "${pFile[$idx]}" == */p$idx.txt ]]; then dfiles+=("${pFile[$idx]}"); dnames="$dnames $idx"; fi
    done
    : > "$dir/lines"; : > "$dir/dups"
    if [[ ${#lfiles[@]} -gt 0 ]]; then
        LC_ALL=C awk -v names="$lnames" '
            function key(r,   k) {
                if (match(r, /^"[^"]*"[ \t]*:/)) { k = substr(r, 2); sub(/"[ \t]*:.*$/, "", k) }
                else if (match(r, /^[^ \t:#"\047][^:#]*:([ \t]|$)/)) { k = substr(r, 1, RLENGTH); sub(/[ \t]*:.*$/, "", k) }
                else return
                print s "\t" idx "\t" k "\t" FNR
            }
            BEGIN { split(names, nm, " ") }
            FNR == 1 { for (a = 1; a < ARGC; a++) if (ARGV[a] == FILENAME) { s = nm[a]; break }; iind = -1; idx = -1 }
            { line = $0; sub(/\r$/, "", line); match(line, /^ */); n = RLENGTH; rest = substr(line, n + 1) }
            rest == "" || rest ~ /^#/ { next }
            rest ~ /^-( |$)/ && (iind < 0 || n == iind) {
                if (iind < 0) iind = n
                idx++; print s "\t" idx "\t#\t" FNR
                rest = substr(rest, 2); sub(/^ +/, "", rest); if (rest != "") key(rest)
                next
            }
            iind >= 0 && n == iind + 2 { key(rest) }' "${lfiles[@]}" > "$dir/lines"
    fi
    if [[ ${#dfiles[@]} -gt 0 ]]; then
        ucDuplicateKeys -i "${dfiles[@]}" | LC_ALL=C awk -F '\t' -v names="$dnames" 'BEGIN { split(names, nm, " ") } { print nm[$1] "\t" substr($0, length($1) + 2) }' > "$dir/dups"
    fi
    LC_ALL=C awk -F '\t' '
        FILENAME == ARGV[1] { fid[$1] = $2; base[$1] = $3; block[$1] = $4; where[$1] = $5; next }
        FILENAME == ARGV[2] { if ($3 == "#") itemLine[$1, $2] = $4; else if (!(($1, $2, $3) in keyLine)) keyLine[$1, $2, $3] = $4; next }
        FILENAME == ARGV[3] {
            s = $1; m = substr($0, length($1) + 2)
            if (block[s] == 1 && match(m, /at line [0-9]+ \(already defined at line [0-9]+/)) {
                t = substr(m, RSTART, RLENGTH); split(t, w, /[^0-9]+/)
                m = substr(m, 1, RSTART - 1) "at line " (w[2] + base[s]) " (already defined at line " (w[3] + base[s]) substr(m, RSTART + RLENGTH)
                sub(/^DUPLICATE KEY: /, "DUPLICATE KEY in a patch: ", m)
            } else sub(/^DUPLICATE KEY: /, "DUPLICATE KEY in " where[s] ": ", m)
            print fid[s] "\t2\t" s "\t0\t" m
            next
        }
        {
            s = substr($1, 2); if (!(s in fid)) next
            i = $2; if (i + 1 > items[s]) items[s] = i + 1; type[s, i] = $3
            for (f = 4; f <= NF; f++) {
                if (!match($f, /^"([^"\\]|\\.)*"=/)) continue
                k = substr($f, 2, RLENGTH - 3); rem = substr($f, RLENGTH + 1)
                e = index(rem, "="); t = (e ? substr(rem, 1, e - 1) : rem); v = (e ? substr(rem, e + 1) : "")
                has[s, i, k] = 1; ktype[s, i, k] = t; kval[s, i, k] = v; keys[s, i] = keys[s, i] SUBSEP k
                if (k == "op") isPatch[s] = 1
            }
        }
        function at(s, i, k) { return ((s, i, k) in keyLine) ? " (line " (keyLine[s, i, k] + base[s]) ")" : "" }
        function out(s, m) { print fid[s] "\t2\t" s "\t1\t" m }
        END {
            for (s in isPatch) for (i = 0; i < items[s]; i++) {
                pre = "PATCH OPERATION #" (i + 1) (((s, i) in itemLine) ? " (line " (itemLine[s, i] + base[s]) ")" : (where[s] != "" ? " in " where[s] : "")) ": "
                if (type[s, i] != "map[string]interface {}") { out(s, pre "not a list of keys (op, path, value)"); continue }
                op = kval[s, i, "op"]; gsub(/"/, "", op)
                extra = ""; ne = 0
                n = split(keys[s, i], ks, SUBSEP)
                for (j = 2; j <= n; j++) if (ks[j] !~ /^(op|path|value|from)$/) { extra = extra (ne++ ? ", " : "") "\"" ks[j] "\"" at(s, i, ks[j]) }
                noValue = (op ~ /^(add|replace|test)$/ && (!((s, i, "value") in has) || ktype[s, i, "value"] == "<nil>"))
                if (!((s, i, "op") in has)) out(s, pre "\"op\" is missing")
                else if (op !~ /^(add|remove|replace|move|copy|test)$/) out(s, pre "unknown op \"" op "\"")
                if (!((s, i, "path") in has)) out(s, pre "\"path\" is missing")
                else if (kval[s, i, "path"] != "\"\"" && kval[s, i, "path"] !~ /^"\//) out(s, pre "\"path\" must start with /")
                if (op ~ /^(move|copy)$/ && !((s, i, "from") in has)) out(s, pre "\"from\" is missing for \"" op "\"")
                if (noValue && ne > 0)
                    out(s, pre "\"" op "\" with an empty value, and " extra (ne > 1 ? " are" : " is") " at the same level as \"value\": kustomize ignores " (ne > 1 ? "them" : "it") " and the patch sets a null value, which can make kubectl apply fail during updates. Indent " (ne > 1 ? "them" : "it") " under \"value\".")
                else {
                    if (noValue) out(s, pre "\"" op "\" " (((s, i, "value") in has) ? "with an empty (null) value" : "without \"value\""))
                    if (ne > 0) out(s, pre "unexpected key" (ne > 1 ? "s " : " ") extra ", ignored by kustomize. Check the indentation and the spelling.")
                }
            }
        }' "$dir/pmeta" "$dir/lines" "$dir/dups" "$dir/ops" >> "$dir/findings"
}
# YAML checks of files: syntax (kubectl parser), duplicate keys and patches. Results are cached by content
# ($ucRoot/checks/<cksum>). All the documents of all the files are parsed by a few kubectl calls.
function ucYamlCheck {
    local dir file i n=0 crc size rest f c off id err files=() sums=() newFiles=() ids=()
    local -A seen fSum chOff
    ucInit
    for file in "$@"; do [[ -f "$file" && -r "$file" ]] && files+=("$file"); done
    [[ ${#files[@]} -gt 0 ]] || return 0
    while read -r crc size rest; do sums+=("${crc}_${size}"); done < <(cksum "${files[@]}" 2>> $logfile)
    [[ ${#sums[@]} -eq ${#files[@]} ]] || return 0
    for (( i = 0; i < ${#files[@]}; i++ )); do
        ucSumOf[${files[i]}]="${sums[i]}"
        [[ -f "$ucRoot/checks/${sums[i]}" || -n "${seen[${sums[i]}]}" ]] && continue
        seen[${sums[i]}]=1; n=$((n + 1)); newFiles+=("${files[i]}"); fSum[$n]="${sums[i]}"
    done
    [[ $n -gt 0 ]] || return 0
    dir=$(mktemp -d "$ucRoot/run.XXXXXXXXXX" 2>> $logfile) || return 0
    {
        # Documents of each file: <file>-<document>.yaml, wrapped in an object that kubectl can read (.w, the wrapper
        # adds 5 lines before the document, indenting doesn't change its meaning), and "<file> <document> <offset> <lines>"
        LC_ALL=C awk -v dir="$dir" '
            function open(i, c) {
                f = dir "/" i "-" c ".yaml"; w = dir "/" i "-" c ".w"; printf "" > f
                printf "apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: c%s-%s\ndoc:\n", i, c > w
            }
            function done(i, c, start, nr) { close(f); print "---" > w; close(w); print i, c, start, nr - start > (dir "/chunks") }
            BEGIN {
                for (i = 1; i < ARGC; i++) {
                    c = 1; start = 0; nr = 0; open(i, c)
                    while ((getline line < ARGV[i]) > 0) {
                        nr++
                        if (line ~ /^---([ \t].*)?$/) { done(i, c, start, nr - 1); c++; start = nr; open(i, c); continue }
                        print line > f; print "  " line > w
                    }
                    close(ARGV[i]); done(i, c, start, nr)
                }
                exit
            }' "${newFiles[@]}"
        while read -r f c off _; do ids+=("$f-$c"); chOff[$f-$c]=$off; done < "$dir/chunks"
        : > "$dir/findings"; : > "$dir/patches"; : > "$dir/errors"
        ucParseBatch "$dir" "$ucPatchTemplate" "$dir/patches" "$dir/errors" "${ids[@]}"
        while IFS=$'\t' read -r id err; do
            printf '%s\t1\t%s\t0\t%s\n' "${id%-*}" "${id#*-}" "$(ucSyntaxMessage "$err" "$dir/$id.yaml" 5 "${chOff[$id]}" '')" >> "$dir/findings"
        done < "$dir/errors"
        ucPatchFindings "$dir"
        ucDuplicateKeys -i "${newFiles[@]}" | LC_ALL=C awk -F '\t' '{ print $1 "\t3\t0\t0\t" substr($0, length($1) + 2) }' >> "$dir/findings"
        # One result file per file, then moved to the cache (other processes never read a partial result)
        LC_ALL=C sort -t "$(printf '\t')" -s -k1,1n -k2,2n -k3,3n -k4,4n "$dir/findings" | LC_ALL=C awk -v dir="$dir" -v n=$n '
            BEGIN { for (i = 1; i <= n; i++) { printf "" > (dir "/r" i); close(dir "/r" i); printf "" > (dir "/c" i); close(dir "/c" i) } split("yaml-syntax yaml-patch duplicate-key", code, " ") }
            {
                if ($1 != prev) { if (prev != "") { close(out); close(outc) } prev = $1; out = dir "/r" $1; outc = dir "/c" $1 }
                m = $0; for (k = 1; k <= 4; k++) sub(/^[^\t]*\t/, "", m)
                print m >> out; print code[$2] >> outc
            }'
        for (( i = 1; i <= n; i++ )); do mv -f "$dir/c$i" "$ucRoot/checks/${fSum[$i]}.codes"; mv -f "$dir/r$i" "$ucRoot/checks/${fSum[$i]}"; done
    } 2>> $logfile
    rm -rf "$dir"
}
# Findings of a file (see ucYamlCheck). $2: file for the code of each finding (yaml-syntax, yaml-patch, duplicate-key)
function ucYamlFindings {
    local sum="${ucSumOf[$1]}" line
    if [[ -z "$sum" || ! -f "$ucRoot/checks/$sum" ]]; then ucYamlCheck "$1"; sum="${ucSumOf[$1]}"; fi
    [[ -n "$sum" && -f "$ucRoot/checks/$sum" ]] || return 0
    if [[ -n "$2" ]]; then cp "$ucRoot/checks/$sum.codes" "$2"; fi
    while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "$line"; done < "$ucRoot/checks/$sum"
}
# Extract the files from the userContent of the SASDeployment objects returned by kubectl
# $1: set directory, $2...: kubectl arguments
function ucExtract {
    local setDir="$1" obj qkey qval n; shift
    declare -A ucCount
    mkdir -p "$setDir/obj"
    : > "$setDir/objects"
    $KUBECTLCMD "$@" -o go-template="$ucTemplate" > "$setDir/raw" 2> "$setDir/error"
    while IFS=$'\t' read -r obj qkey qval; do
        if [[ -z "$obj" || "$obj" == */* || "$obj" == .* ]]; then continue; fi
        if [[ "$qkey" == '#' ]]; then
            mkdir -p "$setDir/obj/$obj/raw" "$setDir/obj/$obj/key" "$setDir/obj/$obj/warn" "$setDir/obj/$obj/assets"
            : > "$setDir/obj/$obj/keys"; : > "$setDir/obj/$obj/collected"
            printf '%s\n' "$obj" >> "$setDir/objects"
            ucCount[$obj]=0
            continue
        fi
        n=$(( ${ucCount[$obj]:-0} + 1 )); ucCount[$obj]=$n
        printf '%s\n' "$qkey" >> "$setDir/obj/$obj/keys"
        ucDecode "$qkey" > "$setDir/obj/$obj/key/$n"
        ucDecode "$qval" > "$setDir/obj/$obj/raw/$n"
    done < "$setDir/raw"
    rm -f "$setDir/raw"
    cat "$setDir/error" >> $logfile
}
# Check and redact the extracted files, then build the userContent blocks
function ucPrepare {
    local setDir="$1" obj objDir n i key keyCount endsNL hasWarn assetFiles=() yamlFiles=() f nonEmpty=() lastBytes=()
    local -A isCollected
    for obj in $(cat "$setDir/objects" 2> /dev/null); do
        objDir="$setDir/obj/$obj"
        keyCount=$(wc -l < "$objDir/keys")
        for (( n = 1; n <= keyCount; n++ )); do
            key=$(cat "$objDir/key/$n")
            # Only names that are safe to use as a path (relative, no '..', no spaces or control characters)
            if [[ -n "$key" && "$key" != /* && "/$key/" != */../* && ! "$key" =~ [^A-Za-z0-9._/@+=,%~:-] ]] && \
               isCollectedAssetPath "./$key" && mkdir -p "$objDir/assets/$(dirname "$key")" 2> /dev/null && \
               cp "$objDir/raw/$n" "$objDir/assets/$key" 2> /dev/null; then
                printf '%s\n' "$n" >> "$objDir/collected"
                assetFiles+=("$objDir/assets/$key")
                if [[ "$key" == *.yaml || "$key" == *.yml ]]; then yamlFiles+=("$objDir/raw/$n"); fi
            fi
        done
    done
    if [[ ${#yamlFiles[@]} -gt 0 ]]; then
        ucYamlCheck "${yamlFiles[@]}"
        for f in "${yamlFiles[@]}"; do ucYamlFindings "$f" "${f%/raw/*}/warn/${f##*/}.codes" > "${f%/raw/*}/warn/${f##*/}"; done
    fi
    # Same rules as the deployment assets
    if [[ ${#assetFiles[@]} -gt 0 ]]; then removeSensitiveData "${assetFiles[@]}" > /dev/null; fi
    for obj in $(cat "$setDir/objects" 2> /dev/null); do
        objDir="$setDir/obj/$obj"
        keyCount=$(wc -l < "$objDir/keys")
        rm -f "$objDir/yaml.entries" "$objDir/json.entries" "$objDir/describe.entries"
        # "<n> <collected> <ends with a new line> <has warnings> <redacted copy>" for each file, then one awk for all
        isCollected=(); nonEmpty=(); lastBytes=()
        while read -r n; do [[ -n "$n" ]] && isCollected[$n]=1; done < "$objDir/collected"
        for (( n = 1; n <= keyCount; n++ )); do
            [[ -n "${isCollected[$n]}" ]] || continue
            key=''; IFS= read -r key < "$objDir/key/$n"
            if [[ -s "$objDir/assets/$key" ]]; then nonEmpty+=("$objDir/assets/$key"); fi
        done
        if [[ ${#nonEmpty[@]} -gt 0 ]]; then read -r -d '' -a lastBytes < <(tail -qc1 "${nonEmpty[@]}" 2>> $logfile | od -An -tx1 -v); fi
        i=0
        for (( n = 1; n <= keyCount; n++ )); do
            if [[ -z "${isCollected[$n]}" ]]; then printf '%s\t0\t0\t0\t\n' "$n"; continue; fi
            key=''; IFS= read -r key < "$objDir/key/$n"
            hasWarn=0; [[ -s "$objDir/warn/$n" ]] && hasWarn=1
            if [[ -s "$objDir/assets/$key" ]]; then
                endsNL=0; [[ "${lastBytes[i]}" == '0a' ]] && endsNL=1; i=$((i + 1))
            else
                endsNL=$hasWarn
            fi
            printf '%s\t1\t%s\t%s\t%s\n' "$n" "$endsNL" "$hasWarn" "$objDir/assets/$key"
        done > "$objDir/manifest"
        LC_ALL=C awk -F '\t' -v dir="$objDir" -v yamlOut="$objDir/yaml.entries" -v jsonOut="$objDir/json.entries" \
            -v descOut="$objDir/describe.entries" '
            function repl(s, from, to,   out, p) { out = ""; while ((p = index(s, from)) > 0) { out = out substr(s, 1, p - 1) to; s = substr(s, p + length(from)) } return out s }
            # Escape a string for JSON, also valid as a YAML double-quoted string
            function jesc(s,   i) {
                if (index(s, "\\")) s = repl(s, "\\", "\\\\")
                if (index(s, "\"")) s = repl(s, "\"", "\\\"")
                if (index(s, "\t")) s = repl(s, "\t", "\\t")
                if (s ~ ctl) for (i = 1; i < 128; i++) if ((i < 32 && i != 9) || i == 127) if (index(s, sprintf("%c", i))) s = repl(s, sprintf("%c", i), sprintf("\\u%04x", i))
                if (index(s, "\342\200\250")) s = repl(s, "\342\200\250", "\\u2028")
                if (index(s, "\342\200\251")) s = repl(s, "\342\200\251", "\\u2029")
                if (index(s, "\302\205")) s = repl(s, "\302\205", "\\u0085")
                return s
            }
            function yamlKey(k) {
                if (k ~ /^[A-Za-z_.\/][A-Za-z0-9_.\/-]*$/ && tolower(k) !~ /^(y|yes|n|no|true|false|on|off|null)$/) return k
                return "\"" jesc(k) "\""
            }
            BEGIN {
                R = "{{ sensitive data removed }}"
                ctl = "["; for (i = 1; i < 32; i++) if (i != 9 && i != 10) ctl = ctl sprintf("%c", i); ctl = ctl sprintf("%c", 127) "]"
            }
            function slurp(f, pre,   l) { while ((getline l < f) > 0) line[++n] = pre l; close(f) }
            {
                collected = $2; endsNL = $3
                key = ""; kf = dir "/key/" $1; first = 1
                while ((getline l < kf) > 0) { key = (first ? l : key "\n" l); first = 0 }
                close(kf); sub(/\n+$/, "", key)
                n = 0; split("", line)
                if (collected) {
                    if ($4 == 1) {
                        slurp(dir "/warn/" $1, "# GET-K8S-INFO WARNING! ")
                        line[++n] = "# GET-K8S-INFO WARNING! Line numbers refer to the original file, without these warning lines."
                    }
                    slurp($5, "")
                }
                if (!collected) {
                    print "  " yamlKey(key) ": \047" R "\047" >> yamlOut
                    print "\"" jesc(key) "\": \"" R "\"" >> jsonOut
                    print "      " key ":  " R >> descOut
                } else {
                    # JSON string
                    js = ""; for (i = 1; i <= n; i++) js = js (i > 1 ? "\\n" : "") jesc(line[i])
                    if (endsNL) js = js "\\n"
                    print "\"" jesc(key) "\": \"" js "\"" >> jsonOut
                    # YAML: literal block style when it represents the content exactly, double-quoted string otherwise
                    safe = 0
                    for (i = 1; i <= n; i++) if (line[i] != "") { safe = (line[i] !~ /^[ \t]/); break }
                    for (i = 1; i <= n && safe; i++)
                        if (line[i] ~ ctl || line[i] ~ /^[ \t]+$/ || index(line[i], "\342\200\250") || index(line[i], "\342\200\251") || index(line[i], "\302\205")) safe = 0
                    if (safe) {
                        t = 0; for (i = n; i > 0 && line[i] == ""; i--) t++
                        nl = t + endsNL
                        print "  " yamlKey(key) ": " (nl == 0 ? "|-" : (nl == 1 ? "|" : "|+")) >> yamlOut
                        for (i = 1; i <= n; i++) print (line[i] == "" ? "" : "    " line[i]) >> yamlOut
                    } else print "  " yamlKey(key) ": \"" js "\"" >> yamlOut
                    # describe prints the content as is
                    print "      " key ":  " (n > 0 ? line[1] : "") >> descOut
                    for (i = 2; i <= n; i++) print line[i] >> descOut
                }
            }' "$objDir/manifest" 2>> $logfile
        rm -f "$objDir/manifest"
        if [[ -s "$objDir/yaml.entries" ]]; then
            { echo 'files:'; cat "$objDir/yaml.entries"; } > "$objDir/block.yaml"
            { echo '"files": {'; sed -e '$!s/$/,/' -e 's/^/    /' "$objDir/json.entries"; echo '}'; } > "$objDir/block.json"
            { echo '    Files:'; cat "$objDir/describe.entries"; } > "$objDir/block.describe"
        else
            echo 'files: {}' > "$objDir/block.yaml"
            echo '"files": {}' > "$objDir/block.json"
            echo '    Files:' > "$objDir/block.describe"
        fi
        rm -f "$objDir/yaml.entries" "$objDir/json.entries" "$objDir/describe.entries"
    done
}
# userContent of the SASDeployment objects of a namespace (used by the describe, yaml and json outputs)
function ucPrepareCluster {
    ucInit
    local setDir="$ucRoot/cluster/$1"
    if [[ -d "$setDir" ]]; then return; fi
    mkdir -p "$setDir"; printf '%s\n' "$1" > "$setDir/source"
    ucExtract "$setDir" -n "$1" get sasdeployments
    ucPrepare "$setDir"
}
# userContent of the SASDeployment files from the deployment assets (before they are redacted)
function ucPrepareAssets {
    local crFile rel setDir
    ucInit
    while IFS= read -r -d '' crFile; do
        rel="${crFile#$TEMPDIR/assets/}"
        echo "    - Expanding the userContent of ${rel}" | tee -a $logfile
        setDir="$ucRoot/asset/$(ucSetId "$rel")"
        mkdir -p "$setDir"; printf '%s\n' "$rel" > "$setDir/source"
        ucYamlFindings "$crFile" "$setDir/crfindings.codes" > "$setDir/crfindings"
        # 'label --local' parses the file without contacting the cluster (the CRD isn't needed); the label is never applied
        ucExtract "$setDir" --kubeconfig="$ucRoot/kubeconfig" --cache-dir="$ucRoot/kcache" --request-timeout=2s \
            label --local -f "$crFile" get-k8s-info=parsed
        ucPrepare "$setDir"
    done < <(grep -rlZE --include='*.yaml' --include='*.yml' '^[[:space:]-]*kind:[[:space:]]*SASDeployment[[:space:]]*$' "$TEMPDIR/assets" 2>> $logfile)
}
# Reason shown when the userContent of an object can't be rebuilt
function ucReason {
    local setDir="$1" err
    if [[ -z "$setDir" ]]; then
        echo 'The userContent of a SASDeployment inside the userContent of another SASDeployment is not expanded.'
    elif [[ ! -d "$setDir" ]]; then
        echo 'The files of userContent were not read.'
    else
        # Last message from kubectl, without the klog prefix (e.g. 'E1214 22:12:19.361168 9927 memcache.go:381] ')
        err=$(grep -v '^[[:space:]]*$' "$setDir/error" 2> /dev/null | tail -1 | \
            sed -E 's/^[EWIF][0-9]{4} [0-9:.]+ +[0-9]+ [^]]*\] //; s/^error: //; s/[^[:print:]]//g; s/["\\]//g' | cut -c1-300)
        echo "The files of userContent could not be read by kubectl${err:+: $err}"
    fi
}
# Redact the output of 'kubectl get sasdeployments -o yaml|json', 'kubectl describe sasdeployments' and the
# SASDeployment files from the deployment assets ('asset' as second argument):
# - spec.userContent: replaced by the block built by ucPrepare (names kept, contents checked and redacted)
# - kubectl.kubernetes.io/last-applied-configuration annotation: value removed (it repeats the whole CR)
# - Other lines containing certificates or passwords: value removed (for assets, left to removeSensitiveData)
# YAML and JSON outputs remain valid, so they can still be parsed (e.g. by kviya).
function redactSasDeployment {
    local file=$1 assetMode=0 format setDir='' ns
    if [[ "$2" == 'asset' ]]; then assetMode=1; fi
    case "${file##*.}" in
        yaml|yml) format='yaml';;
        json) format='json';;
        *) format='describe';;
    esac
    ucInit
    if [[ $assetMode -eq 1 ]]; then
        if [[ "$file" == "$TEMPDIR/assets/"* ]]; then setDir="$ucRoot/asset/$(ucSetId "${file#$TEMPDIR/assets/}")"; fi
    else
        ns="${file#$TEMPDIR/kubernetes/}"; ns="${ns%%/*}"
        setDir="$ucRoot/cluster/$ns"
    fi
    UCREASON="$(ucReason "$setDir")" awk -v format="$format" -v assetMode=$assetMode -v blockDir="${setDir:-/nonexistent}/obj" -v R='{{ sensitive data removed }}' '
    function indentOf(s) { match(s, /^ */); return RLENGTH }
    function spaces(n) { return sprintf("%" n "s", "") }
    function isSensitiveLine(s) { return (s ~ /-----BEGIN / || s ~ /PASSWORD/ || s ~ /SECRET/ || s ~ /ssword: /) }
    function hasBlock(name,   f, l, r) { if (name == "") return 0; f = blockDir "/" name "/block." format; r = ((getline l < f) > 0); close(f); return r }
    function block(name, prefix,   f, l) {
        f = blockDir "/" name "/block." format
        while ((getline l < f) > 0) print (l == "" ? "" : prefix l)
        close(f)
    }
    BEGIN { skipIndent = -1; skipCol = -1; reason = ENVIRON["UCREASON"] }

    # describe: first pass finds where each User Content block ends (last Status: before the next block)
    FNR == NR && format == "describe" {
        if ($0 == "  User Content:") { blocks++; ucStart[blocks] = FNR }
        else if (blocks > 0 && $0 ~ /^Status:/) ucStatus[blocks] = FNR
        else if (blocks > 0 && $0 ~ /^Events:/) ucEvents[blocks] = FNR
        next
    }
    FNR == 1 && format == "describe" {
        for (b = 1; b <= blocks; b++) {
            if (ucStatus[b] > 0) ucEnd[ucStart[b]] = ucStatus[b]
            else if (ucEvents[b] > 0) ucEnd[ucStart[b]] = ucEvents[b]
            else if (b < blocks) ucEnd[ucStart[b]] = ucStart[b + 1]
            else ucEnd[ucStart[b]] = 0
        }
    }

    format == "yaml" {
        n = indentOf($0)
        # Skipping the remaining lines of a replaced value (deeper lines and blank lines)
        if (skipIndent >= 0) {
            if ($0 ~ /^[ \t]*$/ || n > skipIndent) next
            skipIndent = -1
        }
        match($0, /^ *(- +)*/); pre = substr($0, 1, RLENGTH); rest = substr($0, RLENGTH + 1); col = length(pre)
        # Object name (metadata.name)
        if (inMeta && rest !~ /^(#.*)?$/ && col <= metaCol) inMeta = 0
        if (rest ~ /^metadata:[ \t]*$/) { inMeta = 1; metaCol = col; curName = ""; print; next }
        if (inMeta && col == metaCol + 2 && match(rest, /^name:[ \t]+/)) {
            curName = substr(rest, RLENGTH + 1); sub(/[ \t]+#.*$/, "", curName); gsub(/^["\047]|["\047]$/, "", curName)
            print; next
        }
        if (rest ~ /^userContent:([ \t].*)?$/) {
            if (hasBlock(curName)) { print pre "userContent:"; block(curName, spaces(col + 2)) }
            else { print spaces(col) "# GET-K8S-INFO WARNING! " reason; print pre "userContent: \047" R "\047" }
            skipIndent = col; next
        }
        if (rest ~ /^kubectl\.kubernetes\.io\/last-applied-configuration:/) {
            print pre "kubectl.kubernetes.io/last-applied-configuration: \047" R "\047"; skipIndent = col; next
        }
        if (!assetMode && isSensitiveLine($0)) {
            if (match(rest, /^("[^"]*"|\047[^\047]*\047|[^ "\047#][^:]*):([ \t]|$)/)) {
                k = substr(rest, 1, RLENGTH); sub(/[ \t]$/, "", k)
                print pre k " \047" R "\047"; skipIndent = col; next
            }
            if (pre ~ /-/) print pre "\047" R "\047"
            else print spaces(n) R
            next
        }
        print; next
    }

    format == "json" {
        if (inUC) {
            if ($0 ~ ("^" ucPad "},?$")) {
                inUC = 0
                if (ucBuilt) print
                else print ucPad "\"userContent\": \"" R " (GET-K8S-INFO WARNING! " reason ")\"" ($0 ~ /,$/ ? "," : "")
            }
            next
        }
        n = indentOf($0); pad = substr($0, 1, n)
        if (inMeta && $0 ~ ("^" metaPad "},?$")) inMeta = 0
        if ($0 ~ /^ *"metadata": \{$/) { inMeta = 1; metaPad = pad; curName = ""; print; next }
        if (inMeta && n == length(metaPad) + 4 && match($0, /^ *"name": "/)) {
            curName = substr($0, RLENGTH + 1); sub(/",?$/, "", curName); print; next
        }
        if ($0 ~ /^ *"userContent": \{$/) {
            inUC = 1; ucPad = pad; ucBuilt = hasBlock(curName)
            if (ucBuilt) { print; block(curName, pad "    ") }
            next
        }
        if (match($0, /^ *"kubectl\.kubernetes\.io\/last-applied-configuration": /)) {
            print substr($0, 1, RLENGTH) "\"" R "\"" ($0 ~ /,$/ ? "," : ""); next
        }
        if (isSensitiveLine($0) && $0 !~ /[\[{]$/ && $0 !~ /^ *[\]}],?$/) {
            if (match($0, /^ *"([^"\\]|\\.)*": /)) print substr($0, 1, RLENGTH) "\"" R "\"" ($0 ~ /,$/ ? "," : "")
            else print pad "\"" R "\"" ($0 ~ /,$/ ? "," : "")
            next
        }
        print; next
    }

    format == "describe" {
        n = indentOf($0)
        # The raw content of userContent is never printed
        if (inUC) {
            if (FNR == ucEndLine) inUC = 0
            else next
        }
        if (skipCol >= 0) {
            if (n > skipCol && $0 !~ /^ *$/) next
            skipCol = -1
        }
        if ($0 ~ /^Name:/) { curName = $0; sub(/^Name:[ \t]*/, "", curName); sub(/[ \t]+$/, "", curName) }
        if ($0 == "  User Content:") {
            print; inUC = 1; ucEndLine = ucEnd[FNR]
            if (ucEndLine == 0) ucEndLine = -1
            if (hasBlock(curName)) block(curName, "")
            else { print "    Files:  " R; print "    GET-K8S-INFO WARNING! " reason }
            next
        }
        if (idx = index($0, "kubectl.kubernetes.io/last-applied-configuration:")) {
            rest = substr($0, idx + length("kubectl.kubernetes.io/last-applied-configuration:"))
            if (rest ~ /^ *$/) {
                print; skipCol = idx - 1
                print spaces(idx + 1) R
            } else print substr($0, 1, idx - 1) "kubectl.kubernetes.io/last-applied-configuration: " R
            next
        }
        if (isSensitiveLine($0)) {
            if (index($0, ":")) print substr($0, 1, index($0, ":") - 1) ": " R
            else print substr($0, 1, n) R
            next
        }
        print; next
    }
    ' $( [[ $format == 'describe' ]] && echo "$file" ) "$file" > "$file.parsed" 2>> $logfile
    if [[ $? -eq 0 ]]; then
        # Findings of the checks on the SASDeployment file itself
        if [[ $assetMode -eq 1 && -s "$setDir/crfindings" ]]; then
            { sed 's/^/# GET-K8S-INFO WARNING! /' "$setDir/crfindings"; cat "$file.parsed"; } > "$file" 2>> $logfile
            rm -f "$file.parsed"
        else
            mv -f "$file.parsed" "$file" 2>> $logfile
        fi
    else
        # Never keep the original content if redaction fails
        echo "WARNING: Unable to redact $file. Its content was removed." | tee -a $logfile
        rm -f "$file.parsed" 2>> $logfile
        echo '{{ sensitive data removed }}' > "$file"
    fi
}
# Paths referenced by a kustomization file (resources, components, transformers, generators, patches...), one per
# line as "<field><TAB><path>". Remote references (URLs, git) and inline content are skipped.
function kustomizationReferences {
    LC_ALL=C awk '
    function out(field, v) {
        sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v); gsub(/^["\047]|["\047]$/, "", v)
        if (v == "" || v ~ /:\/\// || v ~ /^(github\.com|gitlab\.com|bitbucket\.org)\// || v ~ /^git(@|::)/ || v ~ /\?ref=/ || v ~ /^[|>]/ || v ~ /\{\{/ || v ~ /^\$/) return
        print field "\t" v
    }
    BEGIN { split("resources bases components transformers generators validators configurations crds patchesStrategicMerge", a, " "); for (i in a) listKey[a[i]] = 1 }
    /^[ \t]*(#|$)/ { next }
    /^---/ { top = ""; next }
    match($0, /^[A-Za-z][A-Za-z0-9_]*:/) {
        top = substr($0, 1, RLENGTH - 1); genKey = ""
        rest = substr($0, RLENGTH + 1); sub(/^[ \t]+/, "", rest)
        if ((top in listKey) && rest ~ /^\[/) {
            s = rest; sub(/^\[/, "", s); sub(/\][ \t]*(#.*)?$/, "", s)
            k = split(s, items, ","); for (i = 1; i <= k; i++) { v = items[i]; gsub(/^[ \t]+|[ \t]+$/, "", v); out(top, v) }
        }
        next
    }
    (top in listKey) && match($0, /^[ \t]*- +/) {
        v = substr($0, RLENGTH + 1)
        if (v !~ /^[^ \t]+[ \t]*:([ \t]|$)/) out(top, v)
        next
    }
    (top == "patches" || top == "patchesJson6902" || top == "openapi" || top == "replacements") && match($0, /^[ \t]*(- +)?path:[ \t]*/) { out(top ".path", substr($0, RLENGTH + 1)); next }
    top == "configMapGenerator" || top == "secretGenerator" {
        if (match($0, /^[ \t]*(- +)?[A-Za-z]+:/)) {
            genKey = substr($0, RSTART, RLENGTH); sub(/^[ \t]*(- +)?/, "", genKey); sub(/:$/, "", genKey)
            r = substr($0, RSTART + RLENGTH); sub(/^[ \t]+/, "", r)
            if (genKey == "env" && r != "") out(top ".env", r)
            next
        }
        if ((genKey == "files" || genKey == "envs") && match($0, /^[ \t]*- +/)) {
            v = substr($0, RLENGTH + 1); gsub(/^["\047]|["\047]$/, "", v)
            if (genKey == "files" && index(v, "=")) v = substr(v, index(v, "=") + 1)
            out(top "." genKey, v)
        }
    }' "$1"
}
# Normalize a relative path ('a/./b/../c' -> 'a/c'), without depending on the version of realpath
function ucNormPath {
    local part out=() parts r
    IFS=/ read -ra parts <<< "$1"
    for part in "${parts[@]}"; do
        case "$part" in
            ''|.) ;;
            ..) if [[ ${#out[@]} -gt 0 && "${out[${#out[@]}-1]}" != '..' ]]; then unset "out[$(( ${#out[@]} - 1 ))]"; out=("${out[@]}"); else out+=('..'); fi ;;
            *) out+=("$part") ;;
        esac
    done
    r=$(IFS=/; echo "${out[*]}")
    echo "${r:-.}"
}
# Files of $deploy used by the deployment: the kustomization file of $deploy and what it references, recursively
# (directories through their own kustomization file). Writes $ucRoot/used-files.
# $deploy/kustomization.yaml always exists: the script stops at the start when it's missing.
function deploymentUsedFiles {
    local queue=('kustomization.yaml') k kf dir field ref p
    local -A seen used
    while [[ ${#queue[@]} -gt 0 ]]; do
        k="${queue[0]}"; queue=("${queue[@]:1}")
        [[ -n "${seen[$k]}" ]] && continue
        seen[$k]=1; used[$k]=1; dir=$(dirname "$k")
        while IFS=$'\t' read -r field ref; do
            [[ -z "$ref" ]] && continue
            p=$(ucNormPath "$dir/$ref")
            [[ "$p" == '..' || "$p" == ../* || "$p" == 'sas-bases' || "$p" == sas-bases/* ]] && continue
            if [[ -d "$DEPLOYPATH/$p" ]]; then
                for kf in kustomization.yaml kustomization.yml Kustomization; do
                    if [[ -f "$DEPLOYPATH/$p/$kf" ]]; then queue+=("$(ucNormPath "$p/$kf")"); break; fi
                done
            elif [[ -f "$DEPLOYPATH/$p" ]]; then
                used[$p]=1
            fi
        done < <(kustomizationReferences "$DEPLOYPATH/$k" 2>> $logfile)
    done
    # SASDeployment files are applied by the SAS Deployment Operator
    for p in "$ucRoot"/asset/*/source; do [[ -f "$p" ]] && used[$(cat "$p")]=1; done
    printf '%s\n' "${!used[@]}" | LC_ALL=C sort > "$ucRoot/used-files"
}
# --- Tagged report lines ---
# The assets validation and the upgrade checks are written once, with a tag before each line that says what the line is:
#   \001<type><TAB><code><TAB><file>\002<line of the text report>
# ucReportSplit makes the text report (the lines without tags) and the records used by the JSON files and the master
# report: these never depend on the wording of the text. Types:
#   S  section (code: its key)      C  context: the file or subject of the next findings (c: inside the context)
#   F  finding, O  check without findings, I  information, D  more lines of the finding or information before it
#   U  header line <key> <label> <value>     P  line about the update path     R  release <version> <1: update step> <label>
#   N  note <kind> <title> <verdict> <reason> <link>     X  value for the JSON file only <key> <value> (not in the text)
# The codes of the findings are fixed: other tools use them (docs/report-format.md).
ucAwkTag='
function tg(type, code, file) { gsub(/[\t\002]/, " ", file); return "\001" type "\t" code "\t" file "\002" }
function tx(key, value) { gsub(/[\t\002]/, " ", value); return "\001X\t" key "\t" value "\002" }
# First letter in upper case, except for names (files, objects, commands with a dash or a dot)
function upfirst(t) { return (t ~ /^[a-z]+( |$)/ ? toupper(substr(t, 1, 1)) substr(t, 2) : t) }
'
# $1: type, $2: code, $3: file, $4: line
function ucLine {
    printf '\001%s\t%s\t%s\002%s\n' "$1" "$2" "${3//$'\t'/ }" "$4"
}
# The lines of stdin. $1: type, $2: code (or a file with the code of each line, as @file), $3: file, $4: text before each line
function ucLines {
    local line code="$2" codes=() i=0
    if [[ "$code" == @* ]]; then mapfile -t codes < "${code#@}"; fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        ucLine "$1" "${codes[i]:-${code##@*}}" "$3" "$4$line"; i=$((i + 1))
    done
}
# Number of findings of a tagged file
function ucCount {
    grep -c $'^\001F' "$1"
}
# $1: report (assets-validation, upgrade-checks), $2: tagged file, $3: text report, $4: records. Records (tab-separated):
#   F <report> <section> <context> <severity> <release> <text> <code> <file> <lines of the reports, when not the text>    A <section key> <section title>
#   U <label> <value> <key>    P <text>    S <version> <1: update step> <label>    X <key> <value>
#   N <version> <kind> <title> <verdict> <reason> <link>
# A type that starts with "-" is only for the records: the text report has its own lines (untagged)
# Inside a value: \036 a new line, \035 a new line in the middle of a sentence (type D, code "+"), \034 the next reason
function ucReportSplit {
    : > "$4"
    # Findings about a release of the update path are information, unless the update is in progress ($deploy has it)
    LC_ALL=C awk -v rep="$1" -v recs="$4" '
        function flush() { if (ft != "") print "F\t" rep "\t" sec "\t" ctx sub_ "\t" sev "\t" cur "\t" ft "\t" code "\t" file "\t" vt >> recs; ft = vt = "" }
        # A line as a value: without the indentation and the dash
        function plain(t) { gsub(/\t/, " ", t); gsub(/\r/, "", t); sub(/^ +/, "", t); sub(/^- /, "", t); sub(/ +$/, "", t); return t }
        BEGIN { split("yaml placeholders references", e, " "); for (i in e) err[e[i]] = 1; warn = "warning"; if (rep == "upgrade-checks") sec = "Update path" }
        substr($0, 1, 1) != "\001" { print; next }
        {
            e2 = index($0, "\002"); n = split(substr($0, 2, e2 - 2), q, "\t"); line = substr($0, e2 + 1); y = q[1]
            if (!sub(/^-/, "", y) && y != "X") print line
            if (y == "D") { if (ft != "") ft = ft (q[2] == "+" ? "\035" : "\036") plain(line); next }
            if (y == "V") { vt = vt (vt != "" ? "\036" : "") line; next }
            flush()
            if (y == "X") { print "X\t" q[2] "\t" q[3] >> recs; if (q[2] == "updateInProgress") prog = q[3] }
            else if (y == "S") { sec = line; key = q[2]; ctx = sub_ = ""; print "A\t" key "\t" sec >> recs }
            else if (y == "C") { ctx = plain(line); sub_ = "" }
            else if (y == "c") sub_ = (ctx != "" ? ", " : "") plain(line)
            else if (y == "U") print "U\t" q[3] "\t" q[4] "\t" q[2] >> recs
            else if (y == "P") print "P\t" plain(line) >> recs
            else if (y == "R") { cur = q[2]; sec = "Release " cur; print "S\t" cur "\t" q[3] "\t" q[4] >> recs; warn = (prog ? "warning" : "info") }
            else if (y == "N") {
                print "N\t" cur "\t" q[2] "\t" q[3] "\t" q[4] "\t" q[5] "\t" q[6] >> recs
                if (q[4] != "not-applicable") print "F\t" rep "\t" sec "\t\t" (q[4] == "applies" ? warn : "info") "\t" cur "\t" q[3] ": " q[5] "\t" (q[4] == "applies" ? "note-applies" : "note-check") "\t" >> recs
            } else {
                if (y != "F") sub_ = ""
                sev = (y == "O" ? "ok" : (y == "I" ? "info" : (key in err ? "error" : warn))); code = q[2]; file = q[3]; ft = plain(line)
            }
        }
        END { flush() }' "$2" > "$3" 2>> "$logfile"
}
# Report entries of a section are collected, then printed by ucReportSection
function ucReportEntry {
    cat >> "$ucRoot/section-used"
}
# $1: message when nothing was found. Sets n to the number of entries
function ucReportSection {
    n=$(grep -c $'^\001[^\002]*\002   [^ ]' "$ucRoot/section-used")
    if [[ $n -eq 0 ]]; then ucLine O ok '' "   $1"; else cat "$ucRoot/section-used"; fi
    : > "$ucRoot/section-used"
}
# Report: checks of the deployment assets and of the SASDeployment custom resources
function assetsValidationReport {
    local report="$TEMPDIR/reports/assets-validation.txt" f n obj objDir setDir src name keyCount findings total=0 best bestN d h o
    local deployFiles="" yamlFiles kustFiles field ref dir otherDir found unused collectedFiles=() checkFiles=() n7=0 n8=0
    local -A usedFiles
    ucInit
    : > "$ucRoot/section-used"
    echo "  - Generating the assets validation report" | tee -a $logfile
    {
        echo "get-k8s-info assets validation report"
        echo "Generated by $version on $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "YAML parser: $ucParser"
        echo
        echo "These checks look for common problems in the files used to deploy SAS Viya and compare them with what runs"
        echo "in the cluster. They don't replace a 'kustomize build' or the reconcile job of the SAS Deployment Operator."
        echo "A finding is a strong hint of a problem; no finding doesn't guarantee the deployment is correct. Only file"
        echo "names, line numbers and key names are reported, never values."
        echo
        # Description of the sections printed below
        if [[ "$DEPLOYPATH" != 'unavailable' && -d "$DEPLOYPATH" ]]; then
            echo "1. YAML syntax and structure: syntax errors, duplicate keys (some kustomize versions keep the last value,"
            echo "   others fail) and patch operations (op, path, value) with mistakes kustomize doesn't report."
            echo "2. Placeholders not replaced: placeholders from the sas-bases examples, like {{ STORAGE-CLASS }}."
            echo "3. Missing files and directories referenced by kustomization files: also directories without a kustomization"
            echo "   file, which kustomize can't read."
            echo "4. Windows line endings (CRLF) and byte order marks (BOM)."
            echo "   Checks 1 to 4 cover the files used by the deployment: kustomization.yaml, the files it references and the"
            echo "   SASDeployment files."
            echo "5. Files in site-config not used by the deployment: expected for examples and backups, but also the result of"
            echo "   a file missing from a kustomization.yaml."
            echo "6. SASDeployment custom resources: the files in userContent compared with \$deploy, and the custom resource in"
            echo "   the cluster compared with every SASDeployment file from \$deploy (backups included)."
            echo "7. Deployed release and objects: the release, images and objects of \$deploy (sas-bases, and the output of"
            echo "   'kustomize build' such as site.yaml) compared with the cluster. Workloads created by operators and inputs of"
            echo "   the build (sas.com/admin: none) are left out."
            echo "8. Release requirements: Kubernetes, Kustomize, ingress controllers, configuration files and patches,"
            echo "   against the requirements of the release (System Requirements, What's New, Deployment Notes)."
        else
            echo "6. SASDeployment custom resources: problems in the files in userContent of the custom resource in the cluster."
            echo "8. Release requirements: Kubernetes, ingress controllers and removed workloads still in the cluster, against"
            echo "   the requirements of the release in the cluster (System Requirements, What's New, Deployment Notes)."
        fi
        if [[ "$DEPLOYPATH" != 'unavailable' && -d "$DEPLOYPATH" ]]; then
            deployFiles="$ucRoot/deploy-files"
            # Files from $deploy (without sas-bases, .git and get-k8s-info temporary directories)
            ( cd "$DEPLOYPATH" && find . \( -path "*/.get-k8s-info.tmp.*" -o -path "./sas-bases" -o -name ".git" \) -prune -o \
                ! -type d -printf '%y\t%P\n' 2>> $logfile ) | LC_ALL=C sort -t $'\t' -k2 > "$deployFiles"
            echo; echo "\$deploy: $displayDeployPath"; ucLine X deploy "$displayDeployPath"
            deploymentUsedFiles
            while IFS= read -r f; do [[ -n "$f" ]] && usedFiles[$f]=1; done < "$ucRoot/used-files"
            echo "Files used by the deployment: ${#usedFiles[@]}"; ucLine X filesUsed "${#usedFiles[@]}"
            # Checks 1 to 4: files used by the deployment
            yamlFiles=$(awk -F '\t' -v usedFile="$ucRoot/used-files" 'BEGIN { while ((getline l < usedFile) > 0) used[l] = 1 }
                $2 ~ /\.ya?ml$/ && ($2 in used) {print $2}' "$deployFiles")

            # Files collected as deployment assets
            collectedFiles=()
            while IFS=$'\t' read -r field f; do
                [[ -n "$f" && -n "${usedFiles[$f]}" ]] && isCollectedAssetPath "./$f" "$field" && collectedFiles+=("$DEPLOYPATH/$f")
            done < "$deployFiles"
            checkFiles=()
            while IFS= read -r f; do [[ -n "$f" && -f "$DEPLOYPATH/$f" ]] && checkFiles+=("$DEPLOYPATH/$f"); done <<< "$yamlFiles"
            if [[ ${#checkFiles[@]} -gt 0 ]]; then ucYamlCheck "${checkFiles[@]}"; fi

            echo; ucLine S yaml '' "1. YAML syntax and structure"
            while IFS= read -r f; do
                [[ -z "$f" || ! -f "$DEPLOYPATH/$f" ]] && continue
                findings=$(ucYamlFindings "$DEPLOYPATH/$f" "$ucRoot/codes")
                if [[ -n "$findings" ]]; then { ucLine C '' '' "   $f"; ucLines F "@$ucRoot/codes" "$f" '     - ' <<< "$findings"; } | ucReportEntry "$f"; fi
            done <<< "$yamlFiles"
            ucReportSection "OK: no problems found in $(grep -c . <<< "$yamlFiles") YAML files"
            total=$((total + n))

            echo; ucLine S placeholders '' "2. Placeholders not replaced"
            # "<file><TAB><finding>" for all the files at once, then grouped by file
            if [[ ${#collectedFiles[@]} -gt 0 ]]; then
                LC_ALL=C awk -v prefix="$DEPLOYPATH/" '
                    /^[ \t]*#/ { next }
                    { s = $0; while (match(s, /\{\{ *[A-Za-z0-9_.-]+ *\}\}/)) { print substr(FILENAME, length(prefix) + 1) "\tline " FNR ": " substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH) } }' "${collectedFiles[@]}" 2>> $logfile
            fi | ucReportByFile
            ucReportSection "OK: no placeholders found"
            total=$((total + n))

            echo; ucLine S references '' "3. Missing files and directories referenced by kustomization files"
            kustFiles=$(awk -F '\t' -v usedFile="$ucRoot/used-files" 'BEGIN { while ((getline l < usedFile) > 0) used[l] = 1 }
                $2 ~ /(^|\/)(kustomization\.ya?ml|Kustomization)$/ && ($2 in used) {print $2}' "$deployFiles")
            while IFS= read -r f; do
                [[ -z "$f" ]] && continue
                dir=$(dirname "$DEPLOYPATH/$f")
                findings=$(kustomizationReferences "$DEPLOYPATH/$f" 2>> $logfile | while IFS=$'\t' read -r field ref; do
                    if [[ ! -e "$dir/$ref" ]]; then echo "$field: $ref"
                    # A directory is read through its kustomization file (e.g. an overlay that sas-bases replaced by others)
                    elif [[ -d "$dir/$ref" && ! -f "$dir/$ref/kustomization.yaml" && ! -f "$dir/$ref/kustomization.yml" && ! -f "$dir/$ref/Kustomization" ]]; then
                        echo "$field: $ref (directory without a kustomization file)"
                    fi
                done)
                if [[ -n "$findings" ]]; then { ucLine C '' '' "   $f"; ucLines F missing-reference "$f" '     - ' <<< "$findings"; } | ucReportEntry "$f"; fi
            done <<< "$kustFiles"
            ucReportSection "OK: all references found in $(grep -c . <<< "$kustFiles") kustomization files"
            total=$((total + n))

            echo; ucLine S encoding '' "4. Windows line endings (CRLF) and byte order marks (BOM)"
            if [[ ${#collectedFiles[@]} -gt 0 ]]; then
                LC_ALL=C awk -v prefix="$DEPLOYPATH/" '
                    function flush() { if (f != "" && (crlf || bom)) print f "\t" (crlf ? "CRLF line endings" : "") (crlf && bom ? ", " : "") (bom ? "byte order mark" : "") }
                    FNR == 1 { flush(); f = substr(FILENAME, length(prefix) + 1); crlf = 0; bom = (substr($0, 1, 3) == "\357\273\277") }
                    /\r/ { crlf = 1 }
                    END { flush() }' "${collectedFiles[@]}" 2>> $logfile
            fi | while IFS=$'\t' read -r f findings; do ucLine F file-encoding "$f" "   $f: $findings" | ucReportEntry "$f"; done
            ucReportSection "OK: none found"
            total=$((total + n))

            echo; ucLine S unused '' "5. Files in site-config not used by the deployment"
            unused=$(while IFS=$'\t' read -r field f; do
                [[ "$f" == site-config/* && -z "${usedFiles[$f]}" ]] && isCollectedAssetPath "./$f" "$field" && ucLine I unused-file "$f" "   $f"
            done < "$deployFiles")
            if [[ -n "$unused" ]]; then echo "$unused"; else ucLine I none '' '   None'; fi
        else
            echo; echo "\$deploy: not available"
        fi

        echo; ucLine S sasdeployments '' "6. SASDeployment custom resources"
        n=0; found=0
        for setDir in "$ucRoot"/asset/* "$ucRoot"/cluster/*; do
            [[ -d "$setDir" ]] || continue
            found=$((found + 1))
            src=$(cat "$setDir/source")
            if [[ "$setDir" == */asset/* ]]; then echo; ucLine C '' '' "   File: $src"; else echo; ucLine C '' '' "   Namespace: $src (kubectl get sasdeployments)"; fi
            if [[ -s "$setDir/crfindings" ]]; then n=$((n + 1)); ucLines F "@$setDir/crfindings.codes" "$src" '     - ' < "$setDir/crfindings"; fi
            if [[ ! -s "$setDir/objects" ]]; then
                ucLine F user-content-unreadable '' "     - $(ucReason "$setDir")"; n=$((n + 1)); continue
            fi
            for obj in $(cat "$setDir/objects"); do
                objDir="$setDir/obj/$obj"
                keyCount=$(wc -l < "$objDir/keys")
                ucLine I sasdeployment '' "     SASDeployment $obj: $keyCount files in userContent"
                # Findings of the files in userContent (when they aren't identical to the file in $deploy)
                for (( f = 1; f <= keyCount; f++ )); do
                    [[ -s "$objDir/warn/$f" ]] || continue
                    name=$(cat "$objDir/key/$f")
                    if [[ -n "$deployFiles" ]] && cmp -s "$objDir/raw/$f" "$DEPLOYPATH/$name" 2> /dev/null; then continue; fi
                    n=$((n + 1)); ucLine c '' '' "       $name"; ucLines F "@$objDir/warn/$f.codes" "$name" '         - ' < "$objDir/warn/$f"
                done
                # The cluster object is compared with the same object in every SASDeployment file from $deploy (none of
                # them is assumed to be the one applied): one line each, the details only for the closest one
                if [[ "$setDir" == */cluster/* ]]; then
                    best=''; bestN=-1
                    for otherDir in "$ucRoot"/asset/*/obj/"$obj"; do
                        [[ -d "$otherDir" ]] || continue
                        if [[ -z "$best" ]]; then ucLine I compared-with-files '' "       Compared with the SASDeployment files from \$deploy:"; fi
                        read -r d h o <<< "$(ucCompare "$objDir" "$otherDir" count)"
                        src=$(cat "${otherDir%/obj/*}/source")
                        if [[ $((d + h + o)) -eq 0 ]]; then
                            ucLine D '' '' "         $src: same files, same content <- matches the cluster (currently applied)"
                        else
                            ucLine D '' '' "         $src: $d different, $h only in the cluster, $o only in the file"
                        fi
                        if [[ $bestN -lt 0 || $((d + h + o)) -lt $bestN ]]; then best="$otherDir"; bestN=$((d + h + o)); fi
                    done
                    if [[ $bestN -gt 0 ]]; then
                        ucLine I no-matching-file '' "       None of them matches the cluster. Closest: $(cat "${best%/obj/*}/source")"
                        ucCompare "$objDir" "$best" | ucLines D
                    fi
                fi
                # Compared with the current files
                if [[ -n "$deployFiles" ]]; then
                    ucLine I compared-with-deploy '' "       Compared with \$deploy:"
                    ucCompare "$objDir" '' | ucLines D
                fi
            done
        done
        if [[ $found -eq 0 ]]; then echo; ucLine I none '' "   No SASDeployment custom resources found"
        elif [[ $n -eq 0 ]]; then echo; ucLine O ok '' "   OK: no problems found"; fi
        total=$((total + n))
        if [[ -n "$deployFiles" ]]; then
            deployedReport
            releaseReport
        else
            releaseReport
        fi
        echo; echo "Total: $total file(s) with findings$( [[ $((n7 + n8)) -gt 0 ]] && echo ", $((n7 + n8)) finding(s) about the deployed release, objects and requirements")"
    } > "$ucRoot/assets-validation.tagged" 2>> $logfile
    mkdir -p "$TEMPDIR/.get-k8s-info/records"
    ucReportSplit assets-validation "$ucRoot/assets-validation.tagged" "$report" "$TEMPDIR/.get-k8s-info/records/assets-validation.tsv"
    ucReportJson assets-validation
}
# --- Deployed release and objects (report section 7) ------------------------------------------------------------------
# Objects of manifests (kustomize build output) or of the cluster (collected JSON), parsed by kubectl. Lines:
#   OBJ  <kind> <namespace> <name> <value of the label sas.com/admin> <kind of the controller (ownerReferences)>
#   IMG  <kind>/<name> <container> <image>
#   REF  <kind>/<name> <name of a ConfigMap or Secret used by the pods>
#   META <ConfigMap name> <key> <value>   (only sas-deployment-metadata ConfigMaps)
ucObjTemplate=$(
    M='"map[string]interface {}"'; T='{{"\t"}}'; N='{{"\n"}}'; W="{{\$k}}/{{\$n}}"
    c="IMG${T}${W}${T}{{.name}}${T}{{.image}}${N}"
    c+="{{range .envFrom}}{{if .configMapRef}}REF${T}${W}${T}{{.configMapRef.name}}${N}{{end}}{{if .secretRef}}REF${T}${W}${T}{{.secretRef.name}}${N}{{end}}{{end}}"
    c+="{{range .env}}{{if .valueFrom}}{{if .valueFrom.configMapKeyRef}}REF${T}${W}${T}{{.valueFrom.configMapKeyRef.name}}${N}{{end}}{{if .valueFrom.secretKeyRef}}REF${T}${W}${T}{{.valueFrom.secretKeyRef.name}}${N}{{end}}{{end}}{{end}}"
    printf '%s' "{{\$k := .kind}}{{\$n := \"\"}}{{\$ns := \"\"}}{{\$sa := \"\"}}{{\$own := \"\"}}"
    printf '%s' "{{if eq (printf \"%T\" .metadata) $M}}{{\$n = .metadata.name}}{{if .metadata.namespace}}{{\$ns = .metadata.namespace}}{{end}}"
    printf '%s' "{{if eq (printf \"%T\" .metadata.labels) $M}}{{with index .metadata.labels \"sas.com/admin\"}}{{\$sa = .}}{{end}}{{end}}"
    printf '%s' "{{if eq (printf \"%T\" .metadata.ownerReferences) \"[]interface {}\"}}{{range .metadata.ownerReferences}}{{if eq (printf \"%T\" .) $M}}{{if .controller}}{{\$own = .kind}}{{end}}{{end}}{{end}}{{end}}{{end}}"
    printf '%s' "OBJ${T}{{\$k}}${T}{{\$ns}}${T}{{\$n}}${T}{{\$sa}}${T}{{\$own}}${N}"
    printf '%s' "{{if eq (printf \"%v\" \$k) \"ConfigMap\"}}{{if ge (len (printf \"%v\" \$n)) 23}}{{if eq (slice (printf \"%v\" \$n) 0 23) \"sas-deployment-metadata\"}}"
    printf '%s' "{{if eq (printf \"%T\" .data) $M}}{{range \$dk, \$dv := .data}}META${T}{{\$n}}${T}{{\$dk}}${T}{{\$dv}}${N}{{end}}{{end}}{{end}}{{end}}{{end}}"
    printf '%s' "{{\$ps := \"\"}}{{if eq (printf \"%T\" .spec) $M}}{{if eq (printf \"%T\" .spec.template) $M}}{{if eq (printf \"%T\" .spec.template.spec) $M}}{{\$ps = .spec.template.spec}}{{end}}"
    printf '%s' "{{else if eq (printf \"%T\" .spec.jobTemplate) $M}}{{if eq (printf \"%T\" .spec.jobTemplate.spec) $M}}{{if eq (printf \"%T\" .spec.jobTemplate.spec.template) $M}}{{if eq (printf \"%T\" .spec.jobTemplate.spec.template.spec) $M}}{{\$ps = .spec.jobTemplate.spec.template.spec}}{{end}}{{end}}{{end}}{{end}}{{end}}"
    printf '%s' "{{if eq (printf \"%T\" .template) $M}}{{if eq (printf \"%T\" .template.spec) $M}}{{\$ps = .template.spec}}{{end}}{{end}}"
    printf '%s' "{{if \$ps}}{{range \$ps.containers}}$c{{end}}{{range \$ps.initContainers}}$c{{end}}"
    printf '%s' "{{range \$ps.volumes}}{{if .configMap}}REF${T}${W}${T}{{.configMap.name}}${N}{{end}}{{if .secret}}REF${T}${W}${T}{{.secret.secretName}}${N}{{end}}"
    printf '%s' "{{if .projected}}{{range .projected.sources}}{{if .configMap}}REF${T}${W}${T}{{.configMap.name}}${N}{{end}}{{if .secret}}REF${T}${W}${T}{{.secret.name}}${N}{{end}}{{end}}{{end}}{{end}}{{end}}"
)
# Objects of files ($2...) into $1. Files kubectl can't read are skipped (their names are added to $1.failed).
function ucObjects {
    local objOut="$1" f args=()
    shift
    : > "$objOut"; : > "$objOut.failed"
    for f in "$@"; do [[ -s "$f" ]] && args+=(-f "$f"); done
    [[ ${#args[@]} -gt 0 ]] || return 0
    if ucKubectlParseArgs "$ucObjTemplate" "${args[@]}" > "$objOut" 2>> $logfile; then return 0; fi
    : > "$objOut"
    for f in "$@"; do
        [[ -s "$f" ]] || continue
        ucKubectlParseArgs "$ucObjTemplate" -f "$f" >> "$objOut" 2>> $logfile || printf '%s\n' "$f" >> "$objOut.failed"
    done
}
# As ucKubectlParse, with the -f arguments given ($2...)
function ucKubectlParseArgs {
    local tpl="$1"; shift
    env -u HTTP_PROXY -u http_proxy -u HTTPS_PROXY -u https_proxy -u ALL_PROXY -u all_proxy NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 \
        $KUBECTLCMD --kubeconfig="$ucRoot/kubeconfig" --cache-dir="$ucRoot/kcache" --request-timeout=2s \
        label --local "$@" get-k8s-info=parsed -o go-template="$tpl"
}
# Values of a YAML file that isn't a Kubernetes object ($1), printed by a go-template ($2) applied to its documents (.doc)
function ucDocValues {
    LC_ALL=C awk 'function hdr() { n++; printf "apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: w%d\ndoc:\n", n }
        BEGIN { hdr() } /^---([ \t].*)?$/ { print "---"; hdr(); next } { print "  " $0 } END { print "---" }' "$1" > "$ucRoot/docvalues.yaml"
    ucKubectlParse "$ucRoot/docvalues.yaml" "$2" 2>> $logfile
    rm -f "$ucRoot/docvalues.yaml"
}
# Release information "<NAME|VERSION|RELEASE|DISPLAY_NAME><TAB><value>" from SAS_CADENCE_* keys (stdin: "<key><TAB><value>")
function ucCadenceKeys {
    LC_ALL=C awk -F '\t' '{ k = toupper($1); sub(/^SAS_CADENCE_/, "", k); if (k ~ /^(NAME|VERSION|RELEASE|DISPLAY_NAME)$/ && $2 != "") print k "\t" $2 }'
}
# Section 7: what $deploy describes compared with what runs in the cluster
function deployedReport {
    local dir="$ucRoot/deployed" ns='' nsHow='' f rel m manifests=() clusterFiles=() k v line used crRel newer count
    local -A seen
    n7=0
    mkdir -p "$dir"
    echo; ucLine S deployed '' "7. Deployed release and objects"
    # Built manifests: files with a generated sas-deployment-metadata ConfigMap (kustomize adds a hash to its name)
    while IFS=$'\t' read -r k f; do
        [[ "$k" == 'f' && ( "$f" == *.yaml || "$f" == *.yml ) && "$f" != sas-bases/* ]] && manifests+=("$DEPLOYPATH/$f")
    done < "$ucRoot/deploy-files"
    if [[ ${#manifests[@]} -gt 0 ]]; then
        mapfile -t manifests < <(grep -lE '^  name: sas-deployment-metadata-[a-z0-9]{6,}$' "${manifests[@]}" 2>> $logfile)
    fi
    for m in "${manifests[@]}"; do
        ucObjects "$dir/m$(ucSetId "$m")" "$m"
    done
    # Release information in $deploy (also used by section 8 and the upgrade checks)
    : > "$dir/release"
    if [[ -f "$DEPLOYPATH/sas-bases/.orchestration/cadence.yaml" ]]; then
        ucDocValues "$DEPLOYPATH/sas-bases/.orchestration/cadence.yaml" '{{if eq (printf "%T" .doc) "map[string]interface {}"}}{{if eq (printf "%T" .doc.spec) "map[string]interface {}"}}{{range $k, $v := .doc.spec}}{{$k}}{{"\t"}}{{$v}}{{"\n"}}{{end}}{{end}}{{end}}' | \
            LC_ALL=C awk -F '\t' '{ k = toupper($1); if (k == "DISPLAYNAME") k = "DISPLAY_NAME"; if (k ~ /^(NAME|VERSION|RELEASE|DISPLAY_NAME)$/ && $2 != "") print "sas-bases/.orchestration/cadence.yaml\t" k "\t" $2 }' >> "$dir/release"
    # Older releases: the literals of the sas-deployment-metadata generator
    elif [[ -f "$DEPLOYPATH/sas-bases/base/configmaps.yaml" ]]; then
        ucDocValues "$DEPLOYPATH/sas-bases/base/configmaps.yaml" '{{if eq (printf "%T" .doc) "map[string]interface {}"}}{{if eq (printf "%T" .doc.metadata) "map[string]interface {}"}}{{if eq (printf "%v" .doc.metadata.name) "sas-deployment-metadata"}}{{range .doc.literals}}{{.}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}' | \
            sed 's/=/\t/' | ucCadenceKeys | sed 's|^|sas-bases/base/configmaps.yaml\t|' >> "$dir/release"
    fi
    for f in "$ucRoot"/asset/*/source; do
        [[ -f "$f" ]] || continue
        crRel=$(cat "$f")
        ucKubectlParse "$DEPLOYPATH/$crRel" '{{if eq (printf "%v" .kind) "SASDeployment"}}{{if eq (printf "%T" .spec) "map[string]interface {}"}}NAME{{"\t"}}{{.spec.cadenceName}}{{"\n"}}VERSION{{"\t"}}{{.spec.cadenceVersion}}{{"\n"}}RELEASE{{"\t"}}{{.spec.cadenceRelease}}{{"\n"}}{{end}}{{end}}' 2>> $logfile | \
            grep -v $'\t<no value>$' | LC_ALL=C awk -F '\t' -v f="$crRel" '$2 != "" { print f "\t" $1 "\t" $2 }' >> "$dir/release"
    done
    for m in "${manifests[@]}"; do
        rel="${m#$DEPLOYPATH/}"
        LC_ALL=C awk -F '\t' '$1 == "META" { print $3 "\t" $4 }' "$dir/m$(ucSetId "$m")" | ucCadenceKeys | sed "s|^|$rel\t|" | sort -u >> "$dir/release"
    done
    # Namespace: from the manifests, from kustomization.yaml, or the only Viya namespace collected
    if [[ ${#manifests[@]} -gt 0 ]]; then
        ns=$(cat "$dir"/m* 2> /dev/null | awk -F '\t' '$1 == "OBJ" && $3 != "" { c[$3]++ } END { for (n in c) if (c[n] > max) { max = c[n]; best = n } print best }')
        nsHow='namespace of the objects in the built manifest'
    fi
    if [[ -z "$ns" ]]; then
        ns=$(ucDocValues "$DEPLOYPATH/kustomization.yaml" '{{if eq (printf "%T" .doc) "map[string]interface {}"}}{{if .doc.namespace}}{{.doc.namespace}}{{end}}{{end}}' | head -1)
        nsHow='namespace field of kustomization.yaml'
    fi
    if [[ -z "$ns" ]]; then
        for f in "$TEMPDIR"/kubernetes/*/json/configmaps.json; do
            [[ -f "$f" ]] && grep -q '"name": "sas-deployment-metadata' "$f" 2> /dev/null && { ns="${f%/json/configmaps.json}"; ns="${ns##*/}"; count=$((count + 1)); }
        done
        if [[ ${count:-0} -gt 1 ]]; then ns=''; fi
        nsHow='the only Viya namespace collected'
    fi
    if [[ -z "$ns" ]]; then
        echo; ucLine I skipped '' "   Skipped: the namespace of this deployment couldn't be determined (no namespace in kustomization.yaml)."
        return
    fi
    if [[ ! -d "$TEMPDIR/kubernetes/$ns/json" ]]; then
        echo; ucLine I skipped '' "   Skipped: namespace $ns ($nsHow) wasn't collected."
        return
    fi
    ucLine I namespace '' "   Namespace: $ns ($nsHow)"; ucLine X namespace "$ns"
    printf '%s\n' "$ns" > "$dir/ns"
    for f in configmaps cronjobs daemonsets deployments horizontalpodautoscalers persistentvolumeclaims poddisruptionbudgets podtemplates \
             rolebindings roles serviceaccounts services statefulsets; do
        clusterFiles+=("$TEMPDIR/kubernetes/$ns/json/$f.json")
    done
    # Cluster-scoped objects (CRDs can be large): only to compare with a built manifest
    if [[ ${#manifests[@]} -gt 0 ]]; then
        for f in clusterroles clusterrolebindings customresourcedefinitions; do clusterFiles+=("$TEMPDIR/kubernetes/clusterwide/json/$f.json"); done
    fi
    ucObjects "$dir/cluster" "${clusterFiles[@]}"
    # Kinds that can be compared: the collected files that kubectl could read
    : > "$dir/kinds"
    for f in "${clusterFiles[@]}"; do
        [[ -s "$f" ]] && ! grep -qxF "$f" "$dir/cluster.failed" && printf '%s\n' "${f##*/}" >> "$dir/kinds"
    done

    # Release
    echo; ucLine C '' '' "   Release"
    # Cluster: the sas-deployment-metadata ConfigMaps, and the number of workloads using each one (kustomize gives it a new
    # name when its content changes)
    used=$(LC_ALL=C awk -F '\t' '$1 == "REF" && $3 ~ /^sas-deployment-metadata/ && !(($2, $3) in s) { s[$2, $3] = 1; c[$3]++ }
        END { for (n in c) if (c[n] > max) { max = c[n]; best = n } print best }' "$dir/cluster")
    printf '%s\n' "$used" > "$dir/used"
    LC_ALL=C awk -F '\t' '
        $1 == "REF" && $3 ~ /^sas-deployment-metadata/ && !(($2, $3) in s) { s[$2, $3] = 1; c[$3]++ }
        $1 == "META" { k = toupper($3); sub(/^SAS_CADENCE_/, "", k); if (k ~ /^(NAME|VERSION|RELEASE|DISPLAY_NAME)$/ && $4 != "") { m[++n] = $2 "\t" k "\t" $4; cms[$2] = 1 } }
        END {
            for (i = 1; i <= n; i++) print "cluster:" m[i]
            for (x in cms) print "cluster:" x "\tUSE\t" ((x in c) ? "used by " c[x] " workload(s)" : "not used by any workload")
        }' "$dir/cluster" | sort -u >> "$dir/release"
    if [[ ! -s "$dir/release" ]]; then
        ucLine I no-release-information '' "     No release information found (no sas-bases, SASDeployment file, built manifest or sas-deployment-metadata)."
    else
        LC_ALL=C awk -F '\t' -v used="cluster:$used" "$ucAwkTag"'
            { if (!($1 in seen)) { seen[$1] = 1; order[++n] = $1 } v[$1, $2] = $3 }
            function show(s,   t) {
                t = ((s, "DISPLAY_NAME") in v) ? v[s, "DISPLAY_NAME"] : (((s, "NAME") in v) ? v[s, "NAME"] : "") (((s, "VERSION") in v) ? " " v[s, "VERSION"] : "")
                if ((s, "RELEASE") in v) t = t (t != "" ? ", " : "") "release " v[s, "RELEASE"]
                if ((s, "USE") in v) t = t " (" v[s, "USE"] ")"
                return t
            }
            END {
                # No workload uses a sas-deployment-metadata ConfigMap: the last one (sorted by name) is compared
                if (used == "cluster:") for (i = 1; i <= n; i++) if (order[i] ~ /^cluster:/) used = order[i]
                for (i = 1; i <= n; i++) {
                    s = order[i]; label = s
                    if (s ~ /^cluster:/) { sub(/^cluster:/, "", label); label = "cluster, ConfigMap " label } else label = "$deploy, " s
                    print tg("I", "deployed-release") "     " label ":"; print tg("D") "         " show(s)
                }
                split("NAME VERSION RELEASE", ks, " ")
                for (i = 1; i <= n; i++) {
                    s = order[i]; if (s ~ /^cluster:/) continue
                    d = ""
                    for (j = 1; j <= 3; j++) { k = ks[j]; if (((s, k) in v) && ((used, k) in v) && tolower(v[s, k]) != tolower(v[used, k])) d = d (d == "" ? "" : ", ") tolower(k) " " v[s, k] " (cluster: " v[used, k] ")" }
                    if (d == "") continue
                    if (!(d in files)) dOrder[++dn] = d
                    files[d] = files[d] (d in files && files[d] != "" ? ", " : "") s
                }
                for (i = 1; i <= dn; i++) {
                    print tg("F", "release-mismatch") "     - The cluster runs another release than " files[dOrder[i]] ":"
                    print tg("D") "         " dOrder[i]
                }
            }' "$dir/release" | tee "$dir/release.report"
        n7=$((n7 + $(ucCount "$dir/release.report")))
    fi

    # Images compared with the release in $deploy (sas-bases)
    if [[ -f "$DEPLOYPATH/sas-bases/.orchestration/images.yaml" ]]; then
        echo; ucLine C '' '' "   Images compared with sas-bases/.orchestration/images.yaml"
        ucDocValues "$DEPLOYPATH/sas-bases/.orchestration/images.yaml" '{{if eq (printf "%T" .doc) "map[string]interface {}"}}{{if eq (printf "%T" .doc.spec) "map[string]interface {}"}}{{if eq (printf "%T" .doc.spec.images) "map[string]interface {}"}}{{range $k, $v := .doc.spec.images}}{{$v}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}' > "$dir/images"
        LC_ALL=C awk -F '\t' "$ucAwkTag"'
            # Image name without the registry, and its tag or digest
            function split2(img, r,   p, s) { s = img; p = index(s, "@"); if (p) { r[2] = substr(s, p + 1); s = substr(s, 1, p - 1) } else r[2] = ""
                sub(/^.*\//, "", s); p = index(s, ":"); if (p) { if (r[2] == "") r[2] = substr(s, p + 1); s = substr(s, 1, p - 1) } r[1] = s }
            FILENAME == ARGV[1] { if ($0 != "") { split2($0, r); want[r[1]] = r[2] } next }
            $1 == "OBJ" { sas[$2 "/" $4] = ($5 != ""); next }
            $1 == "IMG" { split2($4, r); if (!(r[1] in want)) next; total++
                if (want[r[1]] != r[2]) { bad++; if (bad <= 25) list[bad] = "       " $2 " (" $3 "): " r[1] " " r[2] " instead of " want[r[1]] } }
            END {
                if (total == 0) { print tg("I", "no-listed-images") "     No container of the cluster uses an image listed in images.yaml."; exit }
                if (bad == 0) { print tg("O", "ok") "     OK: the " total " containers with SAS images use the images of this release"; exit }
                print tg("F", "images-differ-from-release") "     - " bad " of " total " containers use other images than this release (an update not applied, or not finished):"
                for (i = 1; i <= bad && i <= 25; i++) print tg("D") list[i]
                if (bad > 25) print tg("D") "       ... and " (bad - 25) " more"
            }' "$dir/images" "$dir/cluster" | tee "$dir/images.report"
        n7=$((n7 + $(ucCount "$dir/images.report")))
    fi

    # Built manifests compared with the cluster
    echo; ucLine C '' '' "   Output of 'kustomize build' in \$deploy"
    if [[ ${#manifests[@]} -eq 0 ]]; then
        ucLine I none '' "     None found"
        return
    fi
    for m in "${manifests[@]}"; do
        rel="${m#$DEPLOYPATH/}"
        ucLine I manifest "$rel" "     $rel (modified $(date -r "$m" '+%Y-%m-%d %H:%M' 2> /dev/null))"
        if [[ -s "$dir/m$(ucSetId "$m").failed" || ! -s "$dir/m$(ucSetId "$m")" ]]; then
            ucLine F manifest-unreadable "$rel" "       - Can't be read by kubectl (see section 1)"; n7=$((n7 + 1)); continue
        fi
        # Files changed after the build
        newer=$( cd "$DEPLOYPATH" && find kustomization.yaml site-config -path '*/.get-k8s-info.tmp.*' -prune -o -type f -newer "$m" -print 2>> $logfile | LC_ALL=C sort )
        if [[ -n "$newer" ]]; then
            count=$(grep -c . <<< "$newer")
            ucLine F manifest-outdated "$rel" "       - $count file(s) changed after it was built (it doesn't include these changes):"
            head -10 <<< "$newer" | ucLines D '' '' '           '; if [[ $count -gt 10 ]]; then ucLine D '' '' "           ... and $((count - 10)) more"; fi
            n7=$((n7 + 1))
        fi
        if [[ -d "$DEPLOYPATH/sas-bases" ]] && [[ -n "$(find "$DEPLOYPATH/sas-bases" -type f -newer "$m" -print -quit 2>> $logfile)" ]]; then
            ucLine F manifest-older-than-sas-bases "$rel" "       - sas-bases was replaced after it was built (built with another release?)"; n7=$((n7 + 1))
        fi
        LC_ALL=C awk -F '\t' -v ns="$ns" -v kindsFile="$dir/kinds" -v mf="$rel" "$ucAwkTag"'
            BEGIN {
                # Collected file of each kind
                split("ConfigMap configmaps CronJob cronjobs DaemonSet daemonsets Deployment deployments HorizontalPodAutoscaler horizontalpodautoscalers PersistentVolumeClaim persistentvolumeclaims PodDisruptionBudget poddisruptionbudgets PodTemplate podtemplates RoleBinding rolebindings Role roles ServiceAccount serviceaccounts Service services StatefulSet statefulsets ClusterRole clusterroles ClusterRoleBinding clusterrolebindings CustomResourceDefinition customresourcedefinitions", a, " ")
                for (i = 1; i in a; i += 2) file[a[i]] = a[i + 1] ".json"
                while ((getline l < kindsFile) > 0) collected[l] = 1
                workload["Deployment"] = workload["StatefulSet"] = workload["CronJob"] = workload["DaemonSet"] = 1
            }
            FILENAME == ARGV[1] {
                if ($1 == "OBJ") { if ($3 != "" && $3 != ns) next; key = $2 "\t" $4; mObj[key] = $5; mOrder[++mn] = key }
                else if ($1 == "IMG") { if (!(($2 "\t" $3) in mImg)) iOrder[++in_] = $2 "\t" $3; mImg[$2 "\t" $3] = $4 }
                else if ($1 == "REF") { if (!($2 in mRef)) wOrder[++wn] = $2; mRef[$2] = mRef[$2] "\t" $3 }
                next
            }
            $1 == "OBJ" { key = $2 "\t" $4; if (!(key in cObj)) cOrder[++cn] = key; cObj[key] = $5; cOwn[key] = $6; if ($2 == "ConfigMap") cBase[base($4)] = 1 }
            $1 == "IMG" { cImg[$2 "\t" $3] = $4 }
            $1 == "REF" { cRef[$2] = cRef[$2] "\t" $3 }
            function base(s) { sub(/-[a-z0-9]+$/, "", s); return s }
            END {
                # In the manifest, not in the cluster (by sas.com/admin, the selector of each kubectl apply step)
                for (i = 1; i <= mn; i++) {
                    key = mOrder[i]; split(key, kn, "\t")
                    if (!(kn[1] in file) || !(file[kn[1]] in collected) || (key in cObj)) continue
                    # sas.com/admin: none marks inputs of the build (e.g. *-inputs, *-user-configuration ConfigMaps): no apply step
                    # selects them, so they are never in the cluster
                    if (mObj[key] == "none") continue
                    # Generated ConfigMap with another hash: see the generated names below
                    if (kn[1] == "ConfigMap" && match(kn[2], /-[a-z0-9]+$/) && RLENGTH == 11 && (base(kn[2]) in cBase)) { otherHash++; continue }
                    missing++; step = (mObj[key] != "" ? mObj[key] : "no sas.com/admin label"); byStep[step]++
                    if (missing <= 30) mList[missing] = "           " kn[1] " " kn[2] " (" step ")"
                }
                if (missing) {
                    s = ""; split("cluster-wide cluster-local namespace", so, " ")
                    for (j = 1; j <= 3; j++) if (so[j] in byStep) { s = s (s == "" ? "" : ", ") so[j] ": " byStep[so[j]]; delete byStep[so[j]] }
                    for (st in byStep) s = s (s == "" ? "" : ", ") st ": " byStep[st]
                    print tg("F", "objects-missing", mf) "       - " missing " object(s) not in the cluster (" s "). Was each kubectl apply step run?"
                    for (i = 1; i <= missing && i <= 30; i++) print tg("D") mList[i]
                    if (missing > 30) print tg("D") "           ... and " (missing - 30) " more"
                }
                # In the cluster, not in the manifest (SAS workloads only, without those created by a controller, e.g. an operator)
                for (i = 1; i <= cn; i++) {
                    key = cOrder[i]; split(key, kn, "\t")
                    if (!(kn[1] in workload) || cObj[key] == "" || cOwn[key] != "" || (key in mObj)) continue
                    extra++; if (extra <= 30) eList[extra] = "           " kn[1] " " kn[2]
                }
                if (extra) {
                    print tg("F", "workloads-not-in-manifest", mf) "       - " extra " SAS workload(s) in the cluster aren\047t in it (from another release or component, not pruned?):"
                    for (i = 1; i <= extra && i <= 30; i++) print tg("D") eList[i]
                    if (extra > 30) print tg("D") "           ... and " (extra - 30) " more"
                }
                # Generated ConfigMaps and Secrets used by the workloads: same name, other hash
                for (i = 1; i <= wn; i++) {
                    w = wOrder[i]; if (!(w in cRef)) continue
                    nm = split(mRef[w], mr, "\t"); nc = split(cRef[w], cr, "\t"); delete inC
                    for (j = 2; j <= nc; j++) inC[cr[j]] = 1
                    for (j = 2; j <= nm; j++) {
                        if (mr[j] in inC) continue
                        for (q = 2; q <= nc; q++) if (base(cr[q]) == base(mr[j]) && cr[q] != mr[j]) {
                            if (!(w in genSeen)) { genSeen[w] = 1; gen++; if (gen <= 20) gList[gen] = "           " w ": " cr[q] " in the cluster, " mr[j] " in the file" }
                            break
                        }
                    }
                }
                if (gen) {
                    print tg("F", "generated-names-differ", mf) "       - " gen " workload(s) use other generated ConfigMaps/Secrets than the file (it was built again after the"
                    print tg("D", "+") "         last apply, or wasn\047t applied):"
                    for (i = 1; i <= gen && i <= 20; i++) print tg("D") gList[i]
                    if (gen > 20) print tg("D") "           ... and " (gen - 20) " more"
                }
                # Images
                for (i = 1; i <= in_; i++) if (((c = iOrder[i]) in cImg) && cImg[c] != mImg[c]) { img++; if (img <= 20) { split(c, wc, "\t"); iList[img] = "           " wc[1] " (" wc[2] "): " cImg[c] " in the cluster, " mImg[c] " in the file" } }
                if (img) {
                    print tg("F", "images-differ-from-manifest", mf) "       - " img " container(s) run other images than the file:"
                    for (i = 1; i <= img && i <= 20; i++) print tg("D") iList[i]
                    if (img > 20) print tg("D") "           ... and " (img - 20) " more"
                }
                if (otherHash) print tg("F", "configmaps-differ", mf) "       - " otherHash " generated ConfigMap(s) of the file exist in the cluster with another hash (other content)"
                if (!missing && !extra && !gen && !img && !otherHash) print tg("O", "ok", mf) "         OK: the objects, generated ConfigMaps/Secrets and images in the cluster match it"
            }' "$dir/m$(ucSetId "$m")" "$dir/cluster" | tee "$dir/m.report"
        n7=$((n7 + $(ucCount "$dir/m.report")))
    done
}
# --- Release requirements (report section 8) --------------------------------------------------------------------------
# awk functions shared by the release checks: version numbers, release ids (S:YYYY.MM Stable, L:YYYY.MM LTS) and names
ucAwkRel="$ucAwkTag"'
function vnum(v,   a) { split(v, a, "."); return a[1] * 100 + a[2] }
function semver(v,   a, n, i, r) { sub(/^v/, "", v); n = split(v, a, "."); r = 0; for (i = 1; i <= 3; i++) r = r * 1000 + (i <= n ? a[i] + 0 : 0); return r }
function relname(id) { return (substr(id, 1, 1) == "L" ? "LTS " : "Stable ") substr(id, 3) }
function relid(name, ver,   a) {
    name = tolower(name)
    if (name ~ /lts/) p = "L:"; else if (name ~ /stable/) p = "S:"; else return ""
    if (!match(ver, /^[0-9]+\.[0-9]+$/)) return ""
    split(ver, a, "."); return p (ver == "2022.1" ? ver : a[1] "." sprintf("%02d", a[2]))
}
# A rule of a release (rid) applies to a release (id) of the same cadence, up to it (Stable and LTS rules are separate)
function upto(rid, id) { return substr(rid, 1, 1) == substr(id, 1, 1) && vnum(substr(rid, 3)) <= vnum(substr(id, 3)) }
# A file of site-config (f) comes from an example (p: its path in sas-bases/examples): same name, under the same top
# folder. own: folder of the example, when sas-bases still has that file name in another folder: f must be in it
function fromex(f, p, own,   c, b) {
    split(p, c, "/"); b = p; sub(/^.*\//, "", b); f = "/" f
    if (substr(f, length(f) - length(b)) != "/" b || !index(f, c[1])) return 0
    if (own == "") return 1
    if (own == c[1]) { b = "/" own "/" b; return substr(f, length(f) - length(b) + 1) == b }
    return index(f, "/" own "/") > 0
}
function inranges(n, r,   p, i, b, k) { k = split(r, p, ","); for (i = 1; i <= k; i++) { if (split(p[i], b, "-") == 2) { if (n >= b[1] && n <= b[2]) return 1 } else if (n == p[i] + 0) return 1 } return 0 }
'
# Rules table, once per run
function ucRulesFile {
    [[ -s "$ucRoot/rules.tsv" ]] || ucRules > "$ucRoot/rules.tsv"
}
# Release of $deploy and of the cluster: "<assets id> <source> <cluster id> <ConfigMap>", separated by \037 (from section 7)
function ucReleaseIds {
    local dir="$ucRoot/deployed"
    [[ -f "$dir/release" ]] || { printf '\037\037\037\n'; return; }
    LC_ALL=C awk -F '\t' -v used="cluster:$(cat "$dir/used" 2> /dev/null)" "$ucAwkRel"'
        { v[$1, $2] = $3; if (!($1 in seen)) { seen[$1] = 1; o[++n] = $1 } }
        function sid(s) { return ((s, "NAME") in v && (s, "VERSION") in v) ? relid(v[s, "NAME"], v[s, "VERSION"]) : "" }
        END {
            if (used == "cluster:") for (i = 1; i <= n; i++) if (o[i] ~ /^cluster:/) used = o[i]
            for (i = 1; i <= n; i++) if (o[i] !~ /^cluster:/ && (a = sid(o[i])) != "") { src = o[i]; break }
            printf "%s\037%s\037%s\037%s\n", a, src, sid(used), substr(used, 9)
        }' "$dir/release"
}
# Workloads targeted by the patches of files ($@, relative to $DEPLOYPATH): "<file><TAB><kind><TAB><name>"
# (PatchTransformer and kustomization patches targets, and the workloads defined by strategic merge patches)
function ucPatchTargets {
    local f i=0 M='"map[string]interface {}"' T='{{"\t"}}' N='{{"\n"}}' tpl
    tpl="{{\$n := .metadata.name}}{{\$d := .doc}}{{if eq (printf \"%T\" \$d) $M}}"
    tpl+="{{if eq (printf \"%v\" \$d.kind) \"PatchTransformer\"}}{{if eq (printf \"%T\" \$d.target) $M}}{{\$n}}${T}{{\$d.target.kind}}${T}{{\$d.target.name}}${T}{{\$d.target.labelSelector}}${N}{{end}}{{end}}"
    tpl+="{{if eq (printf \"%T\" \$d.patches) \"[]interface {}\"}}{{range \$d.patches}}{{if eq (printf \"%T\" .) $M}}{{if eq (printf \"%T\" .target) $M}}{{\$n}}${T}{{.target.kind}}${T}{{.target.name}}${T}{{.target.labelSelector}}${N}{{end}}{{end}}{{end}}{{end}}"
    tpl+="{{if eq (printf \"%T\" \$d.patchesJson6902) \"[]interface {}\"}}{{range \$d.patchesJson6902}}{{if eq (printf \"%T\" .) $M}}{{if eq (printf \"%T\" .target) $M}}{{\$n}}${T}{{.target.kind}}${T}{{.target.name}}${N}{{end}}{{end}}{{end}}{{end}}"
    tpl+="{{if or (eq (printf \"%v\" \$d.kind) \"Deployment\") (eq (printf \"%v\" \$d.kind) \"StatefulSet\") (eq (printf \"%v\" \$d.kind) \"DaemonSet\") (eq (printf \"%v\" \$d.kind) \"CronJob\")}}{{if eq (printf \"%T\" \$d.metadata) $M}}{{\$n}}${T}{{\$d.kind}}${T}{{\$d.metadata.name}}${N}{{end}}{{end}}{{end}}"
    : > "$ucRoot/targets.yaml"; : > "$ucRoot/targets.files"
    for f in "$@"; do
        i=$((i + 1)); printf '%s\t%s\n' "$i" "$f" >> "$ucRoot/targets.files"
        LC_ALL=C awk -v i="$i" 'function hdr() { n++; printf "apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: f%d-%d\ndoc:\n", i, n }
            BEGIN { hdr() } /^---([ \t].*)?$/ { print "---"; hdr(); next } { print "  " $0 } END { print "---" }' "$DEPLOYPATH/$f" >> "$ucRoot/targets.yaml"
    done
    [[ $i -gt 0 ]] || return 0
    # Files with invalid YAML (reported in section 1) make the whole parse fail: then each file is parsed separately
    if ! ucKubectlParse "$ucRoot/targets.yaml" "$tpl" > "$ucRoot/targets.out" 2>> $logfile; then
        : > "$ucRoot/targets.out"
        for f in "$@"; do
            LC_ALL=C awk 'function hdr() { n++; printf "apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: f%d-%d\ndoc:\n", i, n }
                BEGIN { hdr() } /^---([ \t].*)?$/ { print "---"; hdr(); next } { print "  " $0 } END { print "---" }' i="$(awk -F '\t' -v f="$f" '$2 == f { print $1; exit }' "$ucRoot/targets.files")" "$DEPLOYPATH/$f" > "$ucRoot/target1.yaml"
            ucKubectlParse "$ucRoot/target1.yaml" "$tpl" >> "$ucRoot/targets.out" 2>> $logfile
        done
    fi
    LC_ALL=C awk -F '\t' 'FILENAME == ARGV[1] { file[$1] = $2; next }
        {
            split($1, a, "-"); i = substr(a[1], 2); kind = ($2 == "<no value>" ? "" : $2); name = ($3 == "<no value>" ? "" : $3)
            # Label selectors like app=sas-model-repository
            if (name == "" && $4 != "" && $4 != "<no value>" && match($4, /app(\.kubernetes\.io\/name)?=[a-z0-9-]+/)) { name = substr($4, RSTART, RLENGTH); sub(/^.*=/, "", name) }
            if (name != "") print file[i] "\t" kind "\t" name
        }' "$ucRoot/targets.files" "$ucRoot/targets.out" | LC_ALL=C sort -u
    rm -f "$ucRoot/targets.yaml" "$ucRoot/target1.yaml" "$ucRoot/targets.out" "$ucRoot/targets.files"
}
# Settings of a sas-pyconfig change-configuration.yaml file ($1): "<setting><TAB><value>"
function ucPyconfigSettings {
    local q
    while IFS= read -r q; do
        [[ -n "$q" ]] || continue
        { printf 'apiVersion: v1\nkind: GetK8sInfoWrapper\nmetadata:\n  name: p\ndoc:\n'; ucDecode "$q" | LC_ALL=C awk '{ print "  " $0 }'; } > "$ucRoot/pyconfig.yaml"
        ucKubectlParse "$ucRoot/pyconfig.yaml" '{{if eq (printf "%T" .doc) "[]interface {}"}}{{range .doc}}{{if eq (printf "%T" .) "map[string]interface {}"}}{{.path}}{{"\t"}}{{printf "%v" .value}}{{"\n"}}{{end}}{{end}}{{end}}' 2>> $logfile
    done < <(ucDocValues "$1" '{{if eq (printf "%T" .doc) "map[string]interface {}"}}{{if eq (printf "%v" .doc.kind) "PatchTransformer"}}{{if eq (printf "%T" .doc.patch) "string"}}{{printf "%q" .doc.patch}}{{"\n"}}{{end}}{{end}}{{end}}') | \
        LC_ALL=C awk -F '\t' '$1 ~ /^\/data\// { v = $0; sub(/^[^\t]*\t/, "", v); gsub(/[ \t]+/, " ", v); sub(/^ /, "", v); sub(/ $/, "", v); print substr($1, 7) "\t" v }'
    rm -f "$ucRoot/pyconfig.yaml"
}
# Kubernetes minor versions of the cluster from the collected data: "server|node<TAB><minor>"
function ucK8sData {
    LC_ALL=C awk '/^serverVersion:/ { s = 1 } s && /gitVersion:/ { v = $2; sub(/^v/, "", v); split(v, a, "."); print "server\t" a[1] "." a[2]; exit }' "$TEMPDIR/versions/kubernetes.txt" 2> /dev/null
    LC_ALL=C awk '/^openshiftVersion:/ { split($2, a, "."); print "ocp\t" a[1] "." a[2]; exit }' "$TEMPDIR/versions/kubernetes.txt" 2> /dev/null
    grep -ho '"kubeletVersion": *"v[0-9.]*' "$TEMPDIR/kubernetes/clusterwide/json/nodes.json" 2> /dev/null | LC_ALL=C awk -F '"' '{ v = $4; sub(/^v/, "", v); split(v, a, "."); print "node\t" a[1] "." a[2] }'
}
# Viya namespace when section 7 didn't run (no $deploy): the one saved, else the only collected namespace with a
# sas-deployment-metadata ConfigMap (saved in $ucRoot/deployed/ns). Sets ucNsCandidates to the number of those namespaces.
function ucViyaNamespace {
    local f ns cand=()
    ns=$(cat "$ucRoot/deployed/ns" 2> /dev/null)
    if [[ -z "$ns" ]]; then
        for f in "$TEMPDIR"/kubernetes/*/json/configmaps.json; do
            [[ -f "$f" ]] && grep -q '"name": "sas-deployment-metadata' "$f" 2> /dev/null && { f="${f%/json/configmaps.json}"; cand+=("${f##*/}"); }
        done
        ucNsCandidates=${#cand[@]}
        [[ ${#cand[@]} -eq 1 ]] && { ns="${cand[0]}"; printf '%s\n' "$ns" > "$ucRoot/deployed/ns"; }
    fi
    printf '%s\n' "$ns"
}
# Release of the cluster from the collected data of a namespace ($1), when section 7 didn't run (no $deploy):
# "<release id>\037<ConfigMap>", the sas-deployment-metadata ConfigMap used by most workloads (else the last by name)
function ucClusterRelease {
    local f files=()
    for f in configmaps deployments statefulsets cronjobs daemonsets; do files+=("$TEMPDIR/kubernetes/$1/json/$f.json"); done
    ucObjects "$ucRoot/cluster-release" "${files[@]}"
    LC_ALL=C awk -F '\t' "$ucAwkRel"'
        $1 == "REF" && $3 ~ /^sas-deployment-metadata/ && !(($2, $3) in s) { s[$2, $3] = 1; c[$3]++ }
        $1 == "META" { k = toupper($3); sub(/^SAS_CADENCE_/, "", k); v[$2, k] = $4; cms[$2] = 1 }
        END {
            for (n in c) if (c[n] > max || (c[n] == max && n > best)) { max = c[n]; best = n }
            if (best == "") for (n in cms) if (n > best) best = n
            if (best != "") printf "%s\037%s\n", relid(v[best, "NAME"], v[best, "VERSION"]), best
        }' "$ucRoot/cluster-release"
}
# Section 8: requirements of the release deployed and of the release in $deploy
function releaseReport {
    local dir="$ucRoot/deployed" aId aSrc cId cCm rId f ns img v cm args usedList=() siteFiles=() pyFiles=() patchFiles=() deploy=1
    n8=0
    ucRulesFile
    mkdir -p "$dir"
    : > "$dir/ingress-versions"; : > "$dir/k8s-data"; : > "$dir/targets.tsv"; : > "$dir/pyfiles"; rm -f "$dir/kustomize-version"
    IFS=$'\037' read -r aId aSrc cId cCm <<< "$(ucReleaseIds)"
    # Without $deploy (no section 7): the release and the objects of the Viya namespace collected
    if [[ "$DEPLOYPATH" == 'unavailable' || -z "$DEPLOYPATH" ]]; then
        deploy=''
        ns=$(ucViyaNamespace)
        if [[ -n "$ns" ]]; then
            IFS=$'\037' read -r cId cCm <<< "$(ucClusterRelease "$ns")"
            cp "$ucRoot/cluster-release" "$dir/cluster"
        fi
    fi
    rId="${aId:-$cId}"
    echo; ucLine S requirements '' "8. Release requirements"
    ucLine I rules-up-to '' "   get-k8s-info rules: up to $(LC_ALL=C awk -F '\t' "$ucAwkRel"'$1 == "rel" { l = $2 } END { print relname(l) }' "$ucRoot/rules.tsv")"
    ucLine I cluster-release '' "   Release in the cluster: $( [[ -n "$cId" ]] && LC_ALL=C awk "$ucAwkRel"'BEGIN { print relname(ARGV[1]) }' "$cId" || echo 'unknown')$( [[ -n "$cCm" ]] && echo " (ConfigMap $cCm)")"
    [[ -n "$deploy" ]] && ucLine I deploy-release '' "   Release in \$deploy:    $( [[ -n "$aId" ]] && LC_ALL=C awk "$ucAwkRel"'BEGIN { print relname(ARGV[1]) }' "$aId" || echo 'unknown')$( [[ -n "$aSrc" ]] && echo " ($aSrc)")"
    if [[ -n "$cId" ]]; then ucLine X clusterRelease "$(LC_ALL=C awk "$ucAwkRel"'BEGIN { print relname(ARGV[1]) }' "$cId")"; fi
    if [[ -n "$aId" ]]; then ucLine X deployRelease "$(LC_ALL=C awk "$ucAwkRel"'BEGIN { print relname(ARGV[1]) }' "$aId")"; fi
    [[ -n "$aId$cId" ]] || return
    if [[ -n "$aId" && -n "$cId" && "$aId" != "$cId" ]]; then
        ucLine F release-mismatch '' "   - The cluster and \$deploy have different releases: an update not applied or not finished?"; n8=$((n8 + 1))
    fi

    # Kubernetes: server and nodes, against the release of the cluster and of $deploy
    echo; ucLine C '' '' "   Kubernetes"
    ucK8sData | tee "$dir/k8s-data" | LC_ALL=C awk -F '\t' -v c="$cId" -v a="$aId" "$ucAwkRel"'
        FILENAME == ARGV[1] { if ($1 == "k8s") k8s[$2] = $3; else if ($1 == "ocp") ocp[$2] = $3; next }
        $1 == "server" { server = $2 } $1 == "node" { nodes[$2]++; if (!($2 in seen)) { seen[$2] = 1; no[++nn] = $2 } }
        $1 == "ocp" { ov = $2 }
        function check(id, what,   ok, i, s, bad) {
            if (id == "") return
            # Red Hat OpenShift: SAS supports OpenShift versions
            if (ov != "") {
                if (!(id in ocp)) print tg("I", "openshift-version") "     No OpenShift requirement known for " relname(id) " (" what ")"
                else if (index(" " ocp[id] " ", " " ov " ")) print tg("O", "openshift-version") "     OK: " relname(id) " (" what ") supports OpenShift " ocp[id]
                else print tg("F", "openshift-version") "     - OpenShift " ov ": not supported by " relname(id) " (" what "), which supports " ocp[id]
                return
            }
            if (!(id in k8s)) { print tg("I", "kubernetes-version") "     No Kubernetes requirement known for " relname(id) " (" what ")"; return }
            split(k8s[id], s, " "); delete ok; for (i in s) ok[s[i]] = 1
            bad = ""; if (server != "" && !(server in ok)) bad = server
            for (i = 1; i <= nn; i++) if (!(no[i] in ok) && no[i] != server) bad = bad (bad == "" ? "" : ", ") no[i]
            if (bad == "") print tg("O", "kubernetes-version") "     OK: " relname(id) " (" what ") supports Kubernetes " k8s[id]
            else print tg("F", "kubernetes-version") "     - Kubernetes " bad ": not supported by " relname(id) " (" what "), which supports " k8s[id]
        }
        END {
            t = ""; for (i = 1; i <= nn; i++) t = t (t == "" ? "" : ", ") no[i] " (" nodes[no[i]] " node(s))"
            print tg("I", "cluster-version") "     Cluster: " (ov != "" ? "OpenShift " ov ", " : "") "Kubernetes " (server != "" ? server : "unknown") " (server)" (t != "" ? ", nodes: " t : "")
            if (server == "" && nn == 0) exit
            check(c, "in the cluster"); if (a != c) check(a, "in $deploy")
        }' "$ucRoot/rules.tsv" - | tee "$dir/s8"
    n8=$((n8 + $(ucCount "$dir/s8")))

    # Kustomize on this machine (manual deployments run kustomize build here)
    if [[ -n "$deploy" && -s "$TEMPDIR/versions/kustomize.txt" && -n "$rId" ]]; then
        echo; ucLine C '' '' "   Kustomize (on the machine where get-k8s-info ran)"
        v=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' "$TEMPDIR/versions/kustomize.txt" | head -1)
        printf '%s\n' "$v" > "$dir/kustomize-version"
        LC_ALL=C awk -F '\t' -v id="$rId" -v v="$v" "$ucAwkRel"'$1 == "kust" && $2 == id { want = $3 }
            END {
                if (want == "") { print tg("I", "kustomize-version") "     Kustomize " v ". No requirement known for " relname(id) "."; exit }
                n = split(want, w, " "); for (i = 1; i <= n; i++) if (w[i] == v) ok = 1
                if (ok) print tg("O", "kustomize-version") "     OK: Kustomize " v " (" relname(id) ": " want ")"
                else {
                    print tg("F", "kustomize-version") "     - Kustomize " v "; " relname(id) " requires Kustomize " want (n > 1 ? " (the last one is recommended)" : "") "."
                    print tg("D") "       Applies to manual deployments (kustomize build on this machine). The SAS Deployment Operator and"
                    print tg("D", "+") "       sas-orchestration use the Kustomize version delivered with the release."
                }
            }' "$ucRoot/rules.tsv" | tee "$dir/s8"
        n8=$((n8 + $(ucCount "$dir/s8")))
    fi

    # Ingress controllers (the release in the cluster, or in $deploy when unknown)
    for f in "$TEMPDIR"/versions/*_ingress-controller-version.txt "$TEMPDIR"/versions/*_contour-version.txt; do
        [[ -s "$f" ]] || continue
        ns="${f##*/}"; ns="${ns%_ingress-controller-version.txt}"; ns="${ns%_contour-version.txt}"
        if [[ "$f" == *_contour-version.txt ]]; then
            img=$(tr ' ' '\n' < "$f" | grep -m1 '/contour:'); [[ -n "$img" ]] || img=$(awk '{ print $1 }' "$f")
        else
            img=$(awk '{ print $1 }' "$f")
        fi
        v="${img##*:}"; v="${v%%@*}"; [[ "$img" == *@* ]] && { v="${img%%@*}"; v="${v##*:}"; }
        printf '%s\t%s\t%s\n' "$( [[ "$f" == *_contour-version.txt ]] && echo contour || echo nginx)" "$v" "$ns" >> "$dir/ingress-versions"
        cm=''; args=''
        if [[ "$f" == *_ingress-controller-version.txt && -s "$TEMPDIR/kubernetes/$ns/json/deployments.json" ]]; then
            # The controller ConfigMap (--configmap argument), and the settings SAS requires
            cm=$(ucKubectlParseArgs '{{if .spec}}{{if .spec.template}}{{range .spec.template.spec.containers}}{{range .args}}{{.}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}' -f "$TEMPDIR/kubernetes/$ns/json/deployments.json" 2>> $logfile | \
                grep -m1 -oE -- '--configmap=[^ ]+' | sed 's|.*/||')
            [[ -n "$cm" && "$cm" =~ ^[a-z0-9.-]+$ ]] || cm='ingress-nginx-controller'
            args=$(ucKubectlParseArgs "{{if eq .kind \"ConfigMap\"}}{{if eq .metadata.name \"$cm\"}}{{if .data}}{{range \$k, \$v := .data}}{{if or (eq \$k \"annotations-risk-level\") (eq \$k \"allow-snippet-annotations\") (eq \$k \"strict-validate-path-type\")}}{{\$k}}={{\$v}}{{\"\\n\"}}{{else if eq \$k \"annotation-value-word-blocklist\"}}{{\$k}}=set{{\"\\n\"}}{{end}}{{end}}{{end}}found=1{{\"\\n\"}}{{end}}{{end}}" \
                -f "$TEMPDIR/kubernetes/$ns/json/configmaps.json" 2>> $logfile | tr '\n' ' ')
        fi
        echo; ucLine C '' '' "   $( [[ "$f" == *_contour-version.txt ]] && echo 'Contour' || echo 'ingress-nginx') controller (namespace $ns): $img"
        LC_ALL=C awk -F '\t' -v ids="$cId $aId" -v v="$v" -v contour="$( [[ "$f" == *_contour-version.txt ]] && echo 1)" -v cm="$cm" -v cfg="$args" "$ucAwkRel"'
            BEGIN { nid = split(ids, id, " "); if (nid == 2 && id[1] == id[2]) nid = 1 }
            {
                for (j = 1; j <= nid; j++) {
                    r = vnum(substr(id[j], 3))
                    if ($1 == "nginxmin" && upto($2, id[j]) && semver($3) > semver(nmin[j])) { nmin[j] = $3; nfrom[j] = substr($2, 3) }
                    if ($1 == "contourmin" && upto($2, id[j]) && semver($3) > semver(cmin[j])) { cmin[j] = $3; cfrom[j] = substr($2, 3) }
                    if ($1 == "nginxbad" && upto($2, id[j]) && r <= vnum($3) && semver($4) == semver(v)) bad[j] = $4
                    if ($1 == "nginxretired" && upto($2, id[j])) retired = 1
                }
            }
            END {
                if (v !~ /^v?[0-9]+\.[0-9]+/) { print tg("I", "ingress-version") "     Version unknown (image tag " v ")"; exit }
                for (j = 1; j <= nid; j++) {
                    where = relname(id[j]) (nid == 2 ? (j == 1 ? ", in the cluster," : ", in $deploy,") : "")
                    if (contour) {
                        if (cmin[j] != "" && semver(v) < semver(cmin[j])) print tg("F", "ingress-version") "     - Contour " v ": " where " requires Contour " cmin[j] " or later (since " cfrom[j] ")"
                        else print tg("O", "ingress-version") "     OK: Contour " v " (" where (cmin[j] != "" ? " requires " cmin[j] " or later" : " no minimum known") ")"
                        continue
                    }
                    if (nmin[j] != "" && semver(v) < semver(nmin[j])) print tg("F", "ingress-version") "     - ingress-nginx " v ": " where " requires ingress-nginx " nmin[j] " or later (since " nfrom[j] ")"
                    else if (bad[j] != "") print tg("F", "ingress-version") "     - ingress-nginx " v " isn\047t supported by " where
                    else print tg("O", "ingress-version") "     OK: ingress-nginx " v " (" where (nmin[j] != "" ? " requires " nmin[j] " or later" : " no minimum known") ")"
                }
                if (contour) exit
                if (retired) print tg("F", "ingress-nginx-retired") "     - ingress-nginx was retired by the Kubernetes community in March 2026: SAS supports replacing it with Contour"
                n = split(cfg, c, " "); for (i = 1; i <= n; i++) { split(c[i], kv, "="); s[kv[1]] = kv[2] }
                if (!("found" in s)) { print tg("I", "ingress-settings") "     ConfigMap " cm " not found in the collected data: settings not checked"; exit }
                if (semver(v) >= semver("1.12.0") && s["annotations-risk-level"] != "Critical")
                    print tg("F", "ingress-settings") "     - ConfigMap " cm ": annotations-risk-level must be Critical with ingress-nginx 1.12 and later (Deployment Guide: Required ingress-nginx Controller Configuration)"
                if (s["allow-snippet-annotations"] != "true")
                    print tg("F", "ingress-settings") "     - ConfigMap " cm ": allow-snippet-annotations must be \"true\": the SAS Viya platform requires custom snippets"
                if (!("annotation-value-word-blocklist" in s))
                    print tg("I", "ingress-settings") "     ConfigMap " cm ": annotation-value-word-blocklist isn\047t set (recommended mitigation for CVE-2021-25742, Deployment Guide: ingress-nginx Controller Vulnerability Mitigation)"
                if (s["strict-validate-path-type"] == "false")
                    print tg("I", "ingress-settings") "     ConfigMap " cm ": strict-validate-path-type is false, no longer required by the SAS Viya platform (it can be reverted)"
            }' "$ucRoot/rules.tsv" | tee "$dir/s8"
        n8=$((n8 + $(ucCount "$dir/s8")))
    done

    [[ -n "$rId" ]] || return
    if [[ -n "$deploy" ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && usedList+=("$f"); done < "$ucRoot/used-files"
        while IFS=$'\t' read -r v f; do [[ "$v" == 'f' && "$f" == site-config/* ]] && siteFiles+=("$f"); done < "$ucRoot/deploy-files"

        # Configuration files copied from examples that the release replaced
        echo; ucLine C '' '' "   Configuration files from older releases"
        printf '%s\n' "${siteFiles[@]}" | LC_ALL=C awk -F '\t' -v id="$rId" -v usedFile="$ucRoot/used-files" "$ucAwkRel"'
            BEGIN { while ((getline l < usedFile) > 0) used[l] = 1 }
            FILENAME == ARGV[1] {
                # Removed in a release of the same cadence (Stable or LTS), up to this release
                if ($1 != "exgone" || substr($2, 1, 1) != substr(id, 1, 1) || vnum(substr($2, 3)) > vnum(substr(id, 3))) next
                r++; rx[r] = $3; sub(/^sas-bases\/examples\//, "", rx[r]); ro[r] = $5; rv[r] = substr($2, 3); rp[r] = $3; rn[r] = $4; next
            }
            {
                for (i = 1; i <= r; i++) if (fromex($0, rx[i], ro[i])) {
                    if ($0 in used) u[++nu] = tg("F", "replaced-example", $0) "     - " $0 ": like " rp[i] ", replaced in " rv[i] (rn[i] != "" ? " by " rn[i] : "")
                    break
                }
            }
            END {
                for (i = 1; i <= nu; i++) print u[i]
                if (!nu) print tg("O", "ok") "     OK: none found"
            }' "$ucRoot/rules.tsv" - | tee "$dir/s8"
        n8=$((n8 + $(ucCount "$dir/s8")))

        # Patches and workloads targeting workloads removed or merged by the release
        echo; ucLine C '' '' "   Patches for workloads that no longer exist"
        for f in "${usedList[@]}"; do [[ "$f" != sas-bases/* && ( "$f" == *.yaml || "$f" == *.yml ) ]] && patchFiles+=("$f"); done
        ucPatchTargets "${patchFiles[@]}" | tee "$dir/targets.tsv" | LC_ALL=C awk -F '\t' -v id="$rId" "$ucAwkRel"'
            FILENAME == ARGV[1] { if ($1 == "pod" && upto($2, id)) { r++; rv[r] = substr($2, 3); rk[r] = $3; rn[r] = $4; rr[r] = $5 } next }
            {
                for (i = 1; i <= r; i++) {
                    if (rk[i] != "*" && $2 != "" && rk[i] != $2) continue
                    if (rn[i] ~ /\*$/ ? index($3, substr(rn[i], 1, length(rn[i]) - 1)) == 1 : $3 == rn[i]) {
                        print tg("F", "patch-of-removed-workload", $1) "     - " $1 ": " ($2 != "" ? $2 " " : "") $3 ", removed in " rv[i] (rr[i] != "-" ? " (now " rr[i] ")" : ""); f = 1; break
                    }
                }
            }
            END { if (!f) print tg("O", "ok") "     OK: none found" }' "$ucRoot/rules.tsv" - | tee "$dir/s8"
        n8=$((n8 + $(ucCount "$dir/s8")))
    fi

    # Workloads in the cluster that the release removed
    if [[ -n "$cId" && -s "$dir/cluster" ]]; then
        echo; ucLine C '' '' "   Removed workloads still in the cluster"
        LC_ALL=C awk -F '\t' -v id="$cId" "$ucAwkRel"'
            FILENAME == ARGV[1] { if ($1 == "pod" && upto($2, id)) { r++; rv[r] = substr($2, 3); rk[r] = $3; rn[r] = $4; rr[r] = $5 } next }
            $1 == "OBJ" && $2 ~ /^(Deployment|StatefulSet|DaemonSet|CronJob)$/ {
                for (i = 1; i <= r; i++) {
                    if (rk[i] != "*" && rk[i] != $2) continue
                    if (rn[i] ~ /\*$/ ? index($4, substr(rn[i], 1, length(rn[i]) - 1)) == 1 : $4 == rn[i]) {
                        print tg("F", "removed-workload") "     - " $2 " " $4 ": removed in " rv[i] (rr[i] != "-" ? " (now " rr[i] ")" : "") ", but still in the cluster (not pruned by the update?)"; f = 1; break
                    }
                }
            }
            END { if (!f) print tg("O", "ok") "     OK: none found" }' "$ucRoot/rules.tsv" "$dir/cluster" | tee "$dir/s8"
        n8=$((n8 + $(ucCount "$dir/s8")))
    fi

    # SAS Configurator for Open Source: its settings, compared with the examples of the releases in the upgrade checks
    [[ -n "$deploy" ]] || return
    for f in "${usedList[@]}"; do [[ "$f" == *.y*ml ]] && grep -q 'sas-pyconfig-parameters' "$DEPLOYPATH/$f" 2> /dev/null && pyFiles+=("$f"); done
    printf '%s\n' "${pyFiles[@]}" > "$dir/pyfiles"
    : > "$dir/py-mine"
    for f in "${pyFiles[@]}"; do ucPyconfigSettings "$DEPLOYPATH/$f" | sed "s|^|$f\t|" >> "$dir/py-mine"; done
}
# --- Upgrade checks report ---------------------------------------------------------------------------------------------
# reports/upgrade-checks.txt: the update path from the release in the cluster to the release in $deploy (an update in
# progress) or to the latest release known by the rules, and for every release on the way (also the ones an update
# skips) what applies to this deployment and what to read. Uses the data of the assets validation report (sections 7, 8).
# Facts of the deployment for the notewhen rules of the upgrade checks ("<name><TAB><value>"; kust: lines of the base
# kustomization.yaml without comments). $1: the Viya namespace.
function ucNoteFacts {
    local ns="$1" f="$TEMPDIR/.get-k8s-info/environment/$1.tsv"
    # Environment details (see envRecord)
    [[ -n "$ns" && -f "$f" ]] && LC_ALL=C awk -F '\t' '
        BEGIN { fact["cloudPlatform"] = "platform"; fact["deploymentMethod"] = "method"; fact["platformDatabase"] = "pg" }
        $1 == "F" && ($3 in fact) && $5 != "" { print fact[$3] "\t" $5 }' "$f"
    f="$TEMPDIR/kubernetes/$ns/json/casdeployments.json"
    if [[ -n "$ns" && -f "$f" ]]; then
        printf 'cas\t%s\ncasjson\t%s\n' "$(grep -q '"kind": "CASDeployment"' "$f" && echo yes || echo no)" "$f"
    fi
    f="$TEMPDIR/kubernetes/$ns/json/opendistroclusters.json"
    [[ -n "$ns" && -f "$f" ]] && printf 'opensearch\t%s\n' "$(grep -q '"kind": "OpenDistroCluster"' "$f" && echo internal || echo none)"
    f="$TEMPDIR/kubernetes/clusterwide/json/nodes.json"
    [[ -f "$f" ]] && printf 'rhel7\t%s\n' "$(grep -qE '"osImage": *"Red Hat Enterprise Linux[^"]* 7\.' "$f" && echo 1 || echo 0)"
    if [[ "$DEPLOYPATH" != 'unavailable' && -n "$DEPLOYPATH" && -f "$DEPLOYPATH/kustomization.yaml" ]]; then
        printf 'deploy\t%s\n' "$DEPLOYPATH"
        grep -v '^[[:space:]]*#' "$DEPLOYPATH/kustomization.yaml" | tr -d '\r' | sed 's/^/kust\t/'
    fi
    return 0
}
function upgradeChecksReport {
    local report="$TEMPDIR/reports/upgrade-checks.txt" dir="$ucRoot/deployed" aId aSrc cId cCm f field ref kdir ns
    ucInit
    mkdir -p "$dir"
    ucRulesFile
    echo "  - Generating the upgrade checks report" | tee -a $logfile
    IFS=$'\037' read -r aId aSrc cId cCm <<< "$(ucReleaseIds)"
    # Without $deploy (no section 7): the release of the only Viya namespace collected
    ucNsCandidates=0
    if [[ -z "$cId" ]]; then
        ns=$(ucViyaNamespace)
        [[ -n "$ns" ]] && IFS=$'\037' read -r cId cCm <<< "$(ucClusterRelease "$ns")"
        [[ -s "$dir/ns" ]] || ucNsCandidates=$(ucViyaNamespace > /dev/null; echo "$ucNsCandidates")
    fi
    [[ -s "$dir/k8s-data" ]] || ucK8sData > "$dir/k8s-data"
    # Support level, updates and reconcile of the release in the cluster
    : > "$dir/support"
    if [[ -n "${cId:-$aId}" ]]; then
        { [[ -s "$dir/ns" ]] && ucSasDeploymentStatus "$(cat "$dir/ns")"; } | \
            ucSupportStatus "${cId:-$aId}" "${ucToday:-$(date -u +%Y-%m-%d)}" "$(awk -F '\t' '$1 != "ocp" { print $2 }' "$dir/k8s-data" 2> /dev/null | sort -u | tr '\n' ' ' | sed 's/ $//')" \
                "$(awk -F '\t' '$1 == "ocp" { print $2 }' "$dir/k8s-data" 2> /dev/null)" > "$dir/support"
    fi
    # Facts for the notes (see ucNoteFacts)
    ucNoteFacts "$(cat "$dir/ns" 2> /dev/null)" > "$dir/facts" 2>> "$logfile"
    # sas-bases directories referenced by the kustomization files, and the site-config files (used or not)
    : > "$dir/up-refs"; : > "$dir/up-site"
    if [[ -f "$ucRoot/deploy-files" ]]; then
        while IFS=$'\t' read -r field f; do
            [[ "$f" =~ (^|/)(kustomization\.ya?ml|Kustomization)$ && "$f" != sas-bases/* ]] || continue
            kdir=$(dirname "$f")
            kustomizationReferences "$DEPLOYPATH/$f" 2>> $logfile | while IFS=$'\t' read -r field ref; do
                ref=$(ucNormPath "$kdir/$ref"); [[ "$ref" == sas-bases/* ]] && printf '%s\t%s\n' "$f" "${ref%/}"
            done >> "$dir/up-refs"
        done < "$ucRoot/deploy-files"
        LC_ALL=C awk -F '\t' -v usedFile="$ucRoot/used-files" 'BEGIN { while ((getline l < usedFile) > 0) used[l] = 1 }
            $1 == "f" && $2 ~ /^site-config\// { print $2 "\t" (($2 in used) ? 1 : 0) }' "$ucRoot/deploy-files" > "$dir/up-site"
    fi
    {
        echo "get-k8s-info upgrade checks"
        echo "Generated by $version on $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo
        echo "The update path from the release in the cluster, and for each release on the way (also the releases an"
        echo "update skips: their changes still apply) what affects this deployment and what to read in the documentation"
        echo "(What's New critical changes and Deployment Notes). SAS supports updating a Stable release at most"
        echo "$(LC_ALL=C awk -F '\t' '$1 == "path" && $2 == "stable" { print $3 }' "$ucRoot/rules.tsv") releases ahead, and each Long-Term Support release in order (Versions in Standard Support and"
        echo "Update Paths). This is a first check from the data collected, not a replacement for the documentation."
        echo "Each note shows whether it applies to this deployment and why: from the data collected and the instructions"
        echo "of the note. Notes that can't be decided from the data are listed under 'Check manually'."
        LC_ALL=C awk -F '\t' -v facts="$dir/facts" -v dfiles="$ucRoot/deploy-files" -v c="$cId" -v a="$aId" -v asrc="$aSrc" -v ccm="$cCm" -v dir="$dir" -v nodeploy="$( [[ "$DEPLOYPATH" == 'unavailable' || -z "$DEPLOYPATH" ]] && echo 1)" -v several="$ucNsCandidates" "$ucAwkRel"'
            # A header line, and a line about the path
            # A path ("<text>: <release> -> <release>") in the Upgrade path section: the releases on a line of their own
            function pth(t,   i) { i = index(t, ": "); print tg("-P") t; if (!pths++) print "Upgrade path"
                print "  " substr(t, 1, i); print "    " substr(t, i + 2) }
            function hd(key, label, value) { return "\001U\t" key "\t" label "\t" value "\002" }
            function rd(f, arr,   l, n) { n = 0; while ((getline l < f) > 0) arr[++n] = l; close(f); return n }
            function hasv(v,   i) { for (i = 1; i <= nv; i++) if (vs[i] == v) return 1; return 0 }
            # The release of the range a rule of version v falls in (the first one at or after v)
            function bucket(v,   i) { for (i = 1; i <= nv; i++) if (vnum(vs[i]) >= vnum(v)) return vs[i]; return "" }
            function add(v, line) { out[v] = out[v] line "\n" }
            function addf(v, line) { add(v, line); fnd++ }
            # Requirement checks of an update step (t: k8s, ocp, kust, ingress; st: 1 not met, 0 met, -1 unknown): the reason
            # of the note about that requirement, else listed under Other findings
            function req(v, t, st, line) { if (!((v, t) in rst) || st > rst[v, t]) rst[v, t] = st; rtx[v, t] = rtx[v, t] line "\n"; if (st == 1) fnd++ }
            function filehas(f, str,   l, r) { r = 0; while ((getline l < f) > 0) if (index(l, str)) { r = 1; break } close(f); return r }
            function joinor(a) { gsub(/\|/, " or ", a); return a }
            function plain(t) { gsub(/\001[^\002]*\002/, "", t); gsub(/\n+$/, "", t); gsub(/(^|\n) +(- |OK: )?/, "\n", t); sub(/^\n/, "", t); gsub(/\n/, "\036", t); return t }
            # Reasons are separated by \036: one line each in the text report, \034 in the records ("; " in the JSON files)
            function flat(t) { gsub(/\036/, "; ", t); return t }
            function recs(t) { gsub(/\036/, "\034", t); return t }
            # The search strings of a rule as names: without the punctuation after the name, each one once
            function names(a,   n, x, i, s, r) { n = split(a, x, "|"); r = ""; for (i = 1; i <= n; i++) { sub(/[,)]+$/, "", x[i]); if (!(x[i] in s)) { s[x[i]] = 1; r = r (r != "" ? " or " : "") x[i] } } return r }
            # A note in the text report: title, link and reason
            function notelines(title, url, why2,   n, x, i, s) {
                s = "      - " title "\n" (url != "" ? "        " url "\n\n" : ""); n = split(why2, x, "\036")
                for (i = 1; i <= n; i++) s = s "        " upfirst(x[i]) "\n"
                return s }
            # The other findings of a release: the records first, then the text: OK lines, then INFO and WARNING. Lines of
            # type V are the text of the entry before them (the first one replaces its line, the others are details)
            function others(o,   n, x, i, y, t, e, ty, tx2, det, seen, p, blank, some) {
                n = split(o, x, "\n"); e = 0
                for (i = 1; i <= n; i++) { if (x[i] == "") continue
                    y = substr(x[i], 2, 1); t = substr(x[i], index(x[i], "\002") + 1)
                    if (y == "V") { print "\001-" substr(x[i], 2); if (seen[e]++) det[e] = det[e] "      " t "\n"; else tx2[e] = t; continue }
                    print "\001-" substr(x[i], 2); if (y == "D") continue
                    sub(/^ +(- )?(OK: )?/, "", t); ty[++e] = y; tx2[e] = t }
                print "  Other findings:"; some = 0; blank = 0
                for (p = 1; p <= 2; p++) { if (p == 2 && some) blank = 1
                    for (i = 1; i <= e; i++) { if ((ty[i] == "O") != (p == 1)) continue
                        if (some && (blank || det[i] != "")) print ""
                        print "    " (ty[i] == "O" ? "OK: " : (ty[i] == "F" && inprog ? "WARNING: " : "INFO: ")) tx2[i]; printf "%s", det[i]; some = 1; blank = (det[i] != "") } }
            }
            # A line of the text report only (see others)
            function vw(t) { return "\n" tg("V") t }
            # A condition of a notewhen rule for the release v (id): 1 true, 0 false, -1 unknown, 2 to check manually; why: the reason
            function cond(c, v, id,   t, a, alt, nalt, i, j, l, p, str, hint, m, h, x) {
                t = c; sub(/ .*$/, "", t); a = (index(c, " ") ? substr(c, index(c, " ") + 1) : ""); why = ""
                if (t == "always") { why = "applies to every deployment"; return 1 }
                if (t == "manual") { why = a; return 2 }
                if (t == "cas") { if (fact["cas"] == "yes") { why = "CAS is deployed"; return 1 } if (fact["cas"] == "no") { why = "no CAS server (CASDeployment) in the namespace"; return 0 } why = "CAS deployments were not collected"; return -1 }
                if (t == "casenv") { if (fact["casjson"] == "") { why = "CAS deployments were not collected"; return -1 } if (filehas(fact["casjson"], a)) { why = a " is set in the CAS deployment"; return 1 } why = a " is not set in the CAS deployment"; return 0 }
                if (t == "ref" || t == "refsite" || t == "manualifref") {
                    if (t == "manualifref") { hint = substr(a, index(a, " ") + 1); gsub(/; /, "\036", hint); sub(/ .*$/, "", a) }
                    if (fact["deploy"] == "") { why = "$deploy not available"; return -1 }
                    nalt = split(a, alt, "|")
                    for (i = 1; i <= nkb; i++) for (j = 1; j <= nalt; j++) if (index(kb[i], alt[j]) && !(t == "refsite" && index(kb[i], "sas-bases/"))) {
                        if (t == "manualifref") { why = hint; return 2 }
                        l = kb[i]; gsub(/^[ \t-]+|[ \t]+$/, "", l); why = "kustomization.yaml: " l; return 1 }
                    if (t == "manualifref") return 1
                    why = "kustomization.yaml doesn\047t reference " (nalt > 3 ? "any of the files the note is about" : names(a) (t == "refsite" ? " outside sas-bases" : "")); return 0 }
                if (t == "path" || t == "contains") {
                    if (fact["deploy"] == "") { why = "$deploy not available"; return -1 }
                    if (t == "contains") { str = substr(a, index(a, " ") + 1); sub(/ .*$/, "", a)
                        if (!(a in dfile)) { why = "$deploy has no " a; return 0 }
                        if (filehas(fact["deploy"] "/" a, str)) { why = a " has " str; return 1 } why = a " has no " str; return 0 }
                    nalt = split(a, alt, "|"); for (j = 1; j <= nalt; j++) if ((alt[j] in dfile) || (alt[j] in ddir)) { why = "$deploy has " alt[j]; return 1 }
                    why = "$deploy has no " joinor(a); return 0 }
                if (t == "platform" && a == "openshift") { if (ov != "") { why = "OpenShift " ov; return 1 } if (mlist == "" && fact["platform"] == "") { why = "the platform is unknown"; return -1 }
                    why = "the cluster isn\047t OpenShift" (fact["platform"] != "" ? ": " fact["platform"] : ""); return 0 }
                if (t == "platform") { if (fact["platform"] == "") { why = "the cloud platform is unknown"; return -1 } why = "cloud platform: " fact["platform"]
                    return (a == "aws" && fact["platform"] ~ /EKS|AWS|Amazon/) ? 1 : 0 }
                if (t == "pg") { p = (fact["pg"] ~ /Internal/ ? "internal" : (fact["pg"] ~ /External/ ? "external" : "")); if (p == "") { why = "the location of PostgreSQL is unknown"; return -1 }
                    why = fact["pg"]; sub(/^PostgreSQL - /, "", why); why = "PostgreSQL: " why; return index("," a ",", "," p ",") ? 1 : 0 }
                if (t == "opensearch") { if (fact["opensearch"] == "internal") { why = "internal OpenSearch (OpenDistroCluster) in the namespace"; return 1 }
                    if (fact["opensearch"] == "none") { why = "no internal OpenSearch (OpenDistroCluster) in the namespace"; return 0 } why = "OpenSearch was not collected"; return -1 }
                if (t == "method") { m = fact["method"]
                    if (m ~ /Operator/) { why = "deployed with the SAS Deployment Operator"; return 0 }
                    if (m == "") { why = "the deployment method is unknown"; return -1 }
                    if (m ~ /orchestration/) { why = "deployment method: " m " (Kubernetes commands or sas-orchestration)"; return -1 }
                    why = "deployment method: " m; return 1 }
                if (t == "workload") { if (nobj == 0) { why = "the workloads were not collected"; return -1 } nalt = split(a, alt, "|")
                    for (i = 1; i <= nobj; i++) { split(objl[i], x, "\t"); if (x[1] != "OBJ" || x[2] !~ /^(Deployment|StatefulSet|DaemonSet|CronJob)$/) continue
                        for (j = 1; j <= nalt; j++) if (alt[j] ~ /\*$/ ? index(x[4], substr(alt[j], 1, length(alt[j]) - 1)) == 1 : x[4] == alt[j]) { why = x[2] " " x[4] " is in the cluster"; return 1 } }
                    why = "no " joinor(a) " in the cluster"; return 0 }
                if (t == "requirement") {
                    if (a == "k8s" && ov != "") { why = "OpenShift " ov ": see the OpenShift note"; return 0 }
                    if (a == "ocp" && ov == "") { why = "the cluster isn\047t OpenShift" (fact["platform"] != "" ? ": " fact["platform"] : ""); return 0 }
                    if (a == "kust" && fact["method"] ~ /Operator/) { why = "deployed with the SAS Deployment Operator (it uses the Kustomize delivered with the release)"
                        # Kustomize on this machine is not used: not a finding
                        h = v; if (!((h, a) in rst)) for (i = 1; i <= nh; i++) if (vnum(substr(hop[i], 3)) >= vnum(v)) { h = substr(hop[i], 3); break }
                        if (((h, a) in rst) && !((h, a) in rused)) { rused[h, a] = 1; if (rst[h, a] == 1) fnd-- }
                        return 0 }
                    # A release in between: the requirement of the update step that includes it
                    h = v; if (!((h, a) in rst)) for (i = 1; i <= nh; i++) if (vnum(substr(hop[i], 3)) >= vnum(v)) { h = substr(hop[i], 3); break }
                    if (!((h, a) in rst)) { why = "not checked"; return -1 }
                    rused[h, a] = 1; why = plain(rtx[h, a]) (h != v ? " (update step " h ")" : ""); return (rst[h, a] == 1 ? 1 : (rst[h, a] == 0 ? 0 : -1)) }
                if (t == "ingress" || t == "nginxmin") {
                    if (ni == 0) { why = "no ingress controller was found"; return -1 }
                    for (i = 1; i <= ni; i++) { split(ing[i], x, "\t"); if (x[1] != "nginx") continue
                        why = "ingress-nginx " x[2] " (namespace " x[3] ")"
                        if (t == "nginxmin" && semver(x[2]) < semver(a)) { why = why ", earlier than " a; return 0 } return 1 }
                    why = "the ingress controller is Contour"; return 0 }
                if (t == "pods") { if (podhit[v] != "") { why = podhit[v]; return 1 }
                    why = "none of the removed or merged workloads are in the cluster" (fact["deploy"] != "" ? " or patched in $deploy" : ""); return 0 }
                if (t == "rhel7") { if (fact["rhel7"] == "1") { why = "a node runs Red Hat Enterprise Linux 7"; return 1 } if (fact["rhel7"] == "0") { why = "no node runs Red Hat Enterprise Linux 7"; return 0 } why = "the nodes were not collected"; return -1 }
                why = "unknown condition " t; return -1
            }
            # Verdict of a note of the release v (id): yes, check or no, and vwhy (the reason)
            # The rule of a title can be for the note of a product: "<title> @ <product>"
            function verdict(v, id, title, prod,   i, q, r, n, cs, j, st, yes, man, unk) {
                r = ""; for (i = 1; i <= nnw; i++) { split(nw[i], q, "\t"); if ((q[3] == title || q[3] == title " @ " prod) && index("," q[2] ",", "," id ",")) { r = q[4]; break } }
                if (r == "") { vwhy = "no rule for this note in this get-k8s-info version: read it"; return "check" }
                n = split(r, cs, / && /); yes = ""; man = ""; unk = ""
                for (j = 1; j <= n; j++) { st = cond(cs[j], v, id)
                    if (st == 0) { vwhy = why; return "no" }
                    if (st == 2) man = man (man != "" ? "\036" : "") why
                    else if (st == -1) unk = unk (unk != "" ? "\036" : "") why
                    else if (why != "") yes = yes (yes != "" ? "\036" : "") why }
                if (man != "" || unk != "") { vwhy = man (man != "" && unk != "" ? "\036" : "") unk (yes != "" ? " (" flat(yes) ")" : ""); return "check" }
                vwhy = yes; return "yes" }
            # SAS Configurator for Open Source example: value of a setting in the release of order sq (NONE: not in it)
            function exval(sq, k,   r) { for (r = 1; r <= npc; r++) if (pck[r] == k && inranges(sq, pcr[r])) return pcv[r]; return NONE }
            function have_ex(sq,   r) { for (r = 1; r <= npc; r++) if (inranges(sq, pcr[r])) return 1; return 0 }
            # Words of a list (packages) that are not in another list, in order
            function only(s, t,   n, a, i, w, r) { n = split(t, a, /[ "]+/); for (i = 1; i <= n; i++) w[a[i]] = 1
                n = split(s, a, /[ "]+/); r = ""; for (i = 1; i <= n; i++) if (a[i] != "" && !(a[i] in w)) r = r " " a[i]; return r }
            # Credentials in URLs (proxies, package indexes)
            function redact(s) { gsub(/\/\/[^\/@ ]+@/, "//{{ sensitive data removed }}@", s); return s }
            BEGIN { NONE = "\001" }
            {
                if ($1 == "rel") { seq[$2] = $3; byseq[$3] = $2; if (substr($2, 1, 1) == "S") sl[++ns] = $2; else ll[++nl] = $2; if ($3 > maxseq) maxseq = $3 }
                else if ($1 == "k8s") k8s[$2] = $3
                else if ($1 == "ocp") ocp[$2] = $3
                else if ($1 == "kust") kust[$2] = $3
                else if ($1 == "path") maxstep[$2] = $3
                else if ($1 == "page") pageurl[$2] = $3
                else if ($1 == "notewhen") nw[++nnw] = $0
                else { rule[++nr] = $0 }
            }
            END {
                l = (c != "" ? relname(c) " (ConfigMap " ccm ")" : "unknown"); print ""; print hd("clusterRelease", "Release in the cluster", l) "Release in the cluster: " l
                l = (a != "" ? relname(a) " (" asrc ")" : (nodeploy ? "not available" : "unknown")); print hd("deployRelease", "Release in $deploy", l) "Release in $deploy:     " l
                if (c == "" && several > 1) print tg("P") "Several Viya namespaces were collected: the release of the cluster can\047t be chosen without $deploy."
                l = relname(byseq[maxseq]); print hd("rulesUpTo", "get-k8s-info rules", l) "get-k8s-info rules:     up to " l
                while ((getline l < (dir "/support")) > 0) { split(l, x, "\t"); if (x[1] != "") lb = x[1]; printf "%s%-24s%s\n", hd(tolower(lb), lb, x[2]), (x[1] != "" ? x[1] ":" : ""), x[2] }
                cur = (c != "" ? c : a)
                if (cur == "" || !(cur in seq)) { print ""; print tg("P") "Skipped: the release " (cur != "" ? relname(cur) " isn\047t in the rules of this get-k8s-info version" : "couldn\047t be determined") "."; exit }
                cad = substr(cur, 1, 1)
                # Target: the release in $deploy when newer (update in progress), else the latest release of the cadence
                if (a != "" && c != "" && (a in seq) && seq[a] > seq[cur]) { tgt = a; inprog = 1 }
                else if (cad == "S") tgt = sl[ns]; else tgt = ll[nl]
                print ""
                if (a != "" && c != "" && (a in seq) && seq[a] < seq[c]) print tg("P") "Note: $deploy has an older release than the cluster: is it the $deploy used for this deployment?"
                if (tgt == cur) { print tg("P") "The cluster runs the latest release known by these rules (" relname(cur) "): no update checks."; exit }
                print tx("from", relname(cur)); print tx("to", relname(tgt)); print tx("updateInProgress", inprog + 0)
                if (inprog) pth("Update in progress (or not applied): " relname(cur) " -> " (substr(tgt, 1, 1) == cad ? substr(tgt, 3) : relname(tgt)))
                # Update path: steps of at most maxstep releases in the cadence (LTS: each release)
                if (substr(tgt, 1, 1) == cad) {
                    n = 0; if (cad == "S") for (i = 1; i <= ns; i++) list[++n] = sl[i]; else for (i = 1; i <= nl; i++) list[++n] = ll[i]
                    for (i = 1; i <= n; i++) { if (list[i] == cur) ic = i; if (list[i] == tgt) it = i }
                    step = (cad == "S" ? maxstep["stable"] : maxstep["lts"]) + 0; if (step < 1) step = 1
                    path = relname(cur); nh = 0
                    for (i = ic; i < it; ) { i = (i + step < it ? i + step : it); hop[++nh] = list[i]; print tx("step", relname(list[i])); path = path " -> " substr(list[i], 3) }
                    l = " (" nh (nh == 1 ? " step" : " steps") "): " path
                    if (!inprog) pth("Update path to the latest release known" l); else if (nh > 1) pth("Supported update path" l)
                    if (inprog && it - ic > step) { print tg("F", "unsupported-update-path") "  - The update from " relname(cur) " to " relname(tgt) " isn\047t a supported path: update to each release of the path in order"; fnd++ }
                } else {
                    # Switching between Stable and LTS is a different process, with its own rules
                    print tg("P") "  Switching cadence (" relname(cur) " -> " relname(tgt) "): see Versions in Standard Support and Update Paths."
                    print ""; print "Total: " (fnd + 0) " finding(s)"; exit
                }
                # Releases of the cadence on the way, in order (Stable and LTS are separate paths: an LTS update shows only
                # LTS releases, with the changes since the previous LTS release)
                for (i = ic + 1; i <= it; i++) vs[++nv] = substr(list[i], 3)
                for (i = 1; i <= nh; i++) ishop[substr(hop[i], 3)] = hop[i]
                # Data of this deployment
                nk = rd(dir "/k8s-data", kd); delete minors; mlist = ""
                ov = ""
                for (i = 1; i <= nk; i++) { split(kd[i], x, "\t"); if (x[1] == "ocp") { ov = x[2]; continue } if (!(x[2] in minors)) { minors[x[2]] = 1; mlist = mlist (mlist == "" ? "" : ", ") x[2] } }
                nkv = rd(dir "/kustomize-version", kvv); kv = (nkv ? kvv[1] : "")
                ni = rd(dir "/ingress-versions", ing)
                nrf = rd(dir "/up-refs", refs); nsf = rd(dir "/up-site", site); ntg = rd(dir "/targets.tsv", tgs); npy = rd(dir "/pyfiles", pyf)
                nobj = rd(dir "/cluster", objl)
                # Facts for the notes, and the files of $deploy (paths and their directories)
                while ((getline l < facts) > 0) { split(l, x, "\t"); if (x[1] == "kust") kb[++nkb] = substr(l, 6); else fact[x[1]] = x[2] }
                close(facts)
                if (fact["deploy"] != "") { while ((getline l < dfiles) > 0) { split(l, x, "\t"); dfile[x[2]] = 1; p = x[2]; while (sub(/\/[^\/]*$/, "", p)) ddir[p] = 1 } close(dfiles) }
                # Kubernetes, Kustomize and ingress at each update step
                for (h = 1; h <= nh; h++) {
                    id = hop[h]; v = substr(id, 3)
                    # Red Hat OpenShift: SAS supports OpenShift versions
                    if (ov != "") {
                        if (!(id in ocp)) req(v, "ocp", -1, tg("I", "openshift-version") "     No OpenShift requirement known for " relname(id))
                        else if (!index(" " ocp[id] " ", " " ov " ")) req(v, "ocp", 1, tg("F", "openshift-version") "     - OpenShift " ov " in the cluster isn\047t supported by " relname(id) " (" ocp[id] "): upgrade OpenShift first")
                        else req(v, "ocp", 0, tg("O", "openshift-version") "     OK: OpenShift " ov " (supported: " ocp[id] ")")
                    }
                    else if (!(id in k8s)) req(v, "k8s", -1, tg("I", "kubernetes-version") "     No Kubernetes requirement known for " relname(id))
                    else {
                        split(k8s[id], s, " "); delete ok; for (i in s) ok[s[i]] = 1; bad = ""
                        nm = split(mlist, ml, ", "); for (m = 1; m <= nm; m++) if (!(ml[m] in ok)) bad = bad (bad == "" ? "" : ", ") ml[m]
                        if (mlist == "") req(v, "k8s", -1, tg("I", "kubernetes-version") "     Kubernetes supported: " k8s[id] " (the cluster version is unknown)")
                        else if (bad != "") req(v, "k8s", 1, tg("F", "kubernetes-version") "     - Kubernetes " bad " in the cluster isn\047t supported by " relname(id) " (" k8s[id] "): upgrade Kubernetes first")
                        else req(v, "k8s", 0, tg("O", "kubernetes-version") "     OK: Kubernetes " mlist " (supported: " k8s[id] ")")
                    }
                    if (id in kust) { kreq = kust[id]; gsub(/ /, " or ", kreq)
                        if (kv != "" && index(" " kust[id] " ", " " kv " ") == 0) req(v, "kust", 1, tg("F", "kustomize-version") "     - Kustomize " kreq " required (manual deployments); Kustomize " kv " on the machine where get-k8s-info ran")
                        else if (kv != "") req(v, "kust", 0, tg("O", "kustomize-version") "     OK: Kustomize " kv " on this machine (" kreq " required for manual deployments)")
                        else req(v, "kust", -1, tg("I", "kustomize-version") "     Kustomize " kreq " required for manual deployments")
                    }
                    for (i = 1; i <= ni; i++) {
                        split(ing[i], x, "\t"); mn = ""
                        for (r = 1; r <= nr; r++) { split(rule[r], q, "\t")
                            if (x[1] == "nginx" && q[1] == "nginxmin" && upto(q[2], id) && semver(q[3]) > semver(mn)) mn = q[3]
                            if (x[1] == "contour" && q[1] == "contourmin" && upto(q[2], id) && semver(q[3]) > semver(mn)) mn = q[3] }
                        name = (x[1] == "nginx" ? "ingress-nginx" : "Contour")
                        if (mn != "" && semver(x[2]) < semver(mn)) req(v, "ingress", 1, tg("F", "ingress-version") "     - " name " " x[2] " (namespace " x[3] "); " relname(id) " requires " mn " or later")
                        else if (mn != "") req(v, "ingress", 0, tg("O", "ingress-version") "     OK: " name " " x[2] " (requires " mn " or later)")
                    }
                }
                # Rules of the releases on the way
                for (r = 1; r <= nr; r++) {
                    split(rule[r], q, "\t"); if (q[1] !~ /^(refgone|exgone|pod|nginxretired)$/) continue
                    # Rules of the releases of the cadence (Stable and LTS rules are separate)
                    if (substr(q[2], 1, 1) != cad) continue; qv = substr(q[2], 3)
                    if (vnum(qv) <= vnum(substr(cur, 3)) || vnum(qv) > vnum(substr(tgt, 3))) continue
                    v = bucket(qv); if (v == "") continue
                    if (q[1] == "refgone") for (i = 1; i <= nrf; i++) { split(refs[i], x, "\t"); if (x[2] == q[3]) addf(v, tg("F", "removed-from-sas-bases", x[1]) "     - " x[1] " references " q[3] ", which this release removes (see the Deployment Notes)") }
                    if (q[1] == "exgone") {
                        p = q[3]; sub(/^sas-bases\/examples\//, "", p)
                        for (i = 1; i <= nsf; i++) { split(site[i], x, "\t")
                            if (fromex(x[1], p, q[5])) {
                                if (x[2] == 1) addf(v, tg("F", "replaced-example", x[1]) "     - " x[1] ": the example it comes from (" q[3] ") is replaced" (q[4] != "" ? " by " q[4] : "") ": new configuration format" \
                                    vw(x[1]) vw("The example it comes from is replaced" (q[4] != "" ? " by " q[4] : "") ": new configuration format") vw(q[3]))
                                else add(v, tg("I", "replaced-example", x[1]) "     " x[1] " (not used by the deployment): its example is replaced" (q[4] != "" ? " by " q[4] : ""))
                            }
                        }
                    }
                    if (q[1] == "pod") {
                        for (i = 1; i <= ntg; i++) { split(tgs[i], x, "\t")
                            if ((q[3] == "*" || x[2] == "" || x[2] == q[3]) && (q[4] ~ /\*$/ ? index(x[3], substr(q[4], 1, length(q[4]) - 1)) == 1 : x[3] == q[4]))
                                { addf(v, tg("F", "patch-of-removed-workload", x[1]) "     - " x[1] " targets " x[3] ", which this release removes" (q[5] != "-" ? " (merged into " q[5] "): patch the new workload instead" : "")); podhit[v] = podhit[v] (podhit[v] != "" ? "\036" : "") x[1] " patches " x[3] } }
                        for (i = 1; i <= nobj; i++) { split(objl[i], x, "\t")
                            if (x[1] == "OBJ" && x[2] ~ /^(Deployment|StatefulSet|DaemonSet|CronJob)$/ && (q[3] == "*" || x[2] == q[3]) && (q[4] ~ /\*$/ ? index(x[4], substr(q[4], 1, length(q[4]) - 1)) == 1 : x[4] == q[4]))
                                { add(v, tg("I", "removed-workload") "     " x[2] " " x[4] " is removed by this release" (q[5] != "-" ? " (merged into " q[5] ")" : "") ": tuning or monitoring of it changes"); podhit[v] = podhit[v] (podhit[v] != "" ? "\036" : "") x[2] " " x[4] " is in the cluster" } }
                    }
                    if (q[1] == "nginxretired") for (i = 1; i <= ni; i++) { split(ing[i], x, "\t"); if (x[1] == "nginx") add(v, tg("I", "ingress-nginx-retired") "     ingress-nginx is retired by the Kubernetes community: SAS supports replacing it with Contour") }
                }
                # SAS Configurator for Open Source: settings of the example that change on the way, with the value of this deployment
                # (the global.*enabled switches are set by every deployment that uses it: not compared)
                if (npy) for (r = 1; r <= nr; r++) { split(rule[r], q, "\t"); if (q[1] == "pycfg") { npc++; pck[npc] = q[2]; pcr[npc] = q[3]; pcv[npc] = q[4]; if (!(q[2] in pks)) { pks[q[2]] = 1; pko[++npk] = q[2] } } }
                nmy = rd(dir "/py-mine", myl); for (i = 1; i <= nmy; i++) { split(myl[i], x, "\t"); mine[x[2]] = x[3] }
                if (npy) for (i = 1; i <= nv; i++) {
                    # Compared with the previous release of the path (the release of the cluster for the first one)
                    id = cad ":" vs[i]; prev = ""
                    if (!have_ex(seq[id])) continue
                    for (j = ic + i - 1; j >= 1 && prev == ""; j--) if (have_ex(seq[list[j]])) prev = seq[list[j]]
                    if (prev == "") continue
                    lines = ""; vl = ""
                    for (r = 1; r <= npk; r++) {
                        k = pko[r]; if (k ~ /^global\..*enabled$/) continue
                        o = exval(prev, k); n = exval(seq[id], k); if (o == n) continue
                        my = ((k in mine) ? "this deployment: " redact(mine[k]) : "not set in this deployment")
                        md2 = vw("  this deployment: " ((k in mine) ? redact(mine[k]) (mine[k] == n ? " (same as the new example)" : "") : "not set"))
                        if (n == NONE) vl = vl vw(k " (removed from the example)") md2
                        else if (o == NONE) vl = vl vw(k " (new in the example)") md2 ((k in mine) && mine[k] == n ? "" : vw("  new example:     " redact(n)))
                        else if (k !~ /(pip_install_packages|pip_r_packages|^default_r\.packages)$/) vl = vl vw(k) md2 ((k in mine) && mine[k] == n ? "" : vw("  new example:     " redact(n)))
                        if (n == NONE) lines = lines tg("D") "         " k ": removed from the example (" my ")\n"
                        else if (o == NONE) lines = lines tg("D") "         " k ": new in the example: " redact(n) " (" my ")\n"
                        else if (k ~ /(pip_install_packages|pip_r_packages|^default_r\.packages)$/) {
                            ad = only(n, o); rm = only(o, n); miss = ((k in mine) ? only(ad, mine[k]) : "")
                            if (ad == "" && rm == "") continue
                            vl = vl vw(k) (ad != "" ? vw("  the example adds:" ad) : "") (rm != "" ? vw("  the example removes:" rm) : "") \
                                ((k in mine) ? (miss != "" ? vw("  not in this deployment:" miss) : (ad != "" ? vw("  this deployment has them") : "")) : vw("  this deployment: not set"))
                            lines = lines tg("D") "         " k ":" (ad != "" ? " the example adds" ad ";" : "") (rm != "" ? " the example removes" rm ";" : "") \
                                ((k in mine) ? (miss != "" ? " not in this deployment:" miss : " this deployment has them") : " not set in this deployment") "\n"
                        } else lines = lines tg("D") "         " k ": example " redact(o) " -> " redact(n) " (" my ")\n"
                    }
                    if (lines != "") add(vs[i], tg("I", "open-source-configurator") "     The SAS Configurator for Open Source example (change-configuration.yaml) changes:\n" substr(lines, 1, length(lines) - 1) vw("The SAS Configurator for Open Source example (change-configuration.yaml) changes") vl)
                }
                # Each release: the notes of its cadence with their verdict, then the other findings
                split("critical before after", kname, " "); kidx["C"] = 1; kidx["B"] = 2; kidx["A"] = 3
                for (i = 1; i <= nv; i++) {
                    v = vs[i]; nid = cad ":" v; delete vtxt; delete vkind; print ""
                    l = ((v in ishop) ? "update step: " relname(ishop[v]) : "changes included in the next update step")
                    print "\001R\t" v "\t" ((v in ishop) ? 1 : 0) "\t" l "\002Release " v " (" l ")"
                    for (k = 1; k <= 3; k++) for (r = 1; r <= nr; r++) { split(rule[r], q, "\t")
                        if (q[1] != "note" || q[2] != nid || kidx[q[3]] != k) continue
                        vd = verdict(v, nid, q[4], q[6]); u = ((q[5] in pageurl) ? pageurl[q[5]] : "")
                        l = q[4] (q[6] != "" ? " (" q[6] ")" : ""); gsub(/[\t\002]/, " ", vwhy); cnt[vd]++
                        # By verdict, then by kind
                        vtxt[vd] = vtxt[vd] "\001-N\t" kname[k] "\t" l "\t" (vd == "yes" ? "applies" : (vd == "check" ? "check" : "not-applicable")) "\t" recs(vwhy) "\t" u "\002\n" \
                            (vtxt[vd] != "" ? "\n" : "") (vkind[vd] != k ? "    [" kname[k] "]\n" : "") notelines(l, u, vwhy); vkind[vd] = k }
                    any = 0; split("yes check no", vds, " "); split("Applies to this deployment|Check manually|Doesn\047t apply", vhd, "|")
                    for (k = 1; k <= 3; k++) if (vtxt[vds[k]] != "") { if (any++) print ""; print "  " vhd[k] ":"; printf "%s", vtxt[vds[k]] }
                    o = ""; split("k8s ocp kust ingress", rq, " "); for (k = 1; k <= 4; k++) if (((v, rq[k]) in rtx) && !((v, rq[k]) in rused)) o = o rtx[v, rq[k]]
                    o = o out[v]
                    if (o != "") { if (any++) print ""; others(o) }
                    if (!any) print "  Nothing known for this release"
                }
                print ""; print "Total: " (fnd + 0) " finding(s); notes: " (cnt["yes"] + 0) " apply, " (cnt["check"] + 0) " to check manually, " (cnt["no"] + 0) " don\047t apply"
            }' "$ucRoot/rules.tsv"
    } > "$dir/upgrade-checks.tagged" 2>> $logfile
    mkdir -p "$TEMPDIR/.get-k8s-info/records"
    ucReportSplit upgrade-checks "$dir/upgrade-checks.tagged" "$report" "$TEMPDIR/.get-k8s-info/records/upgrade-checks.tsv"
    ucReportJson upgrade-checks
}
# Findings "<file><TAB><finding>" (stdin, grouped by file) as report entries
function ucReportByFile {
    local f finding prev='' lines=()
    while IFS=$'\t' read -r f finding || [[ ${#lines[@]} -gt 0 ]]; do
        if [[ "$f" != "$prev" && ${#lines[@]} -gt 0 ]]; then
            { ucLine C '' '' "   $prev"; printf '%s\n' "${lines[@]}" | ucLines F placeholder "$prev" '     - '; } | ucReportEntry "$prev"
            lines=()
        fi
        [[ -n "$f" ]] || break
        prev="$f"; lines+=("$finding")
    done
}
# Compare the files of userContent of an object ($1) with another object ($2) or with $deploy ($2 empty)
function ucCompare {
    local objDir="$1" otherDir="$2" f name onlyHere=() onlyThere=() different=() keyCount
    declare -A here there
    keyCount=$(wc -l < "$objDir/keys")
    for (( f = 1; f <= keyCount; f++ )); do here[$(cat "$objDir/key/$f")]=$f; done
    if [[ -n "$otherDir" ]]; then
        keyCount=$(wc -l < "$otherDir/keys")
        for (( f = 1; f <= keyCount; f++ )); do there[$(cat "$otherDir/key/$f")]=$f; done
    else
        while IFS=$'\t' read -r f name; do [[ -n "$name" ]] && there[$name]=0; done < "$ucRoot/deploy-files"
        # SASDeployment files don't include themselves
        for f in "$ucRoot"/asset/*/source; do [[ -f "$f" ]] && unset "there[$(cat "$f")]"; done
    fi
    for name in "${!here[@]}"; do
        if [[ -z "${there[$name]+x}" ]]; then
            # Entries for directories (e.g. sas-bases) exist in $deploy without being files
            if [[ -z "$otherDir" && -e "$DEPLOYPATH/$name" ]]; then continue; fi
            onlyHere+=("$name")
        elif [[ -n "$otherDir" ]]; then
            cmp -s "$objDir/raw/${here[$name]}" "$otherDir/raw/${there[$name]}" || different+=("$name")
        else
            cmp -s "$objDir/raw/${here[$name]}" "$DEPLOYPATH/$name" 2> /dev/null || different+=("$name")
        fi
    done
    for name in "${!there[@]}"; do [[ -z "${here[$name]+x}" ]] && onlyThere+=("$name"); done
    # $3 = count: only "<different> <only here> <only there>"
    if [[ "$3" == 'count' ]]; then echo "${#different[@]} ${#onlyHere[@]} ${#onlyThere[@]}"; return; fi
    if [[ ${#onlyHere[@]} -eq 0 && ${#onlyThere[@]} -eq 0 && ${#different[@]} -eq 0 ]]; then echo "         OK: same files, same content"; return; fi
    if [[ ${#different[@]} -gt 0 ]]; then echo "         Different content (${#different[@]}):"; printf '%s\n' "${different[@]}" | LC_ALL=C sort | sed 's/^/           /'; fi
    local hereLabel='Only in userContent' thereLabel='Missing from userContent'
    if [[ -n "$otherDir" ]]; then hereLabel='Only in the cluster'; thereLabel='Only in the file'; fi
    if [[ ${#onlyHere[@]} -gt 0 ]]; then echo "         $hereLabel (${#onlyHere[@]}):"; printf '%s\n' "${onlyHere[@]}" | LC_ALL=C sort | sed 's/^/           /'; fi
    if [[ ${#onlyThere[@]} -gt 0 ]]; then echo "         $thereLabel (${#onlyThere[@]}):"; printf '%s\n' "${onlyThere[@]}" | LC_ALL=C sort | sed 's/^/           /'; fi
}
# Path of a deployment asset relative to its assets directory (rsdRel): $TEMPDIR/assets/<path> or the copies from
# userContent. Returns 1 for other files and for paths with special characters.
function rsdAssetPath {
    rsdRel=''
    case "$1" in
        "$TEMPDIR/assets/"*) rsdRel="${1#"$TEMPDIR/assets/"}" ;;
        "$TEMPDIR/.get-k8s-info/usercontent/"*/*/obj/*/assets/*) rsdRel="${1#"$TEMPDIR/.get-k8s-info/usercontent/"*/*/obj/*/assets/}" ;;
        *) return 1 ;;
    esac
    [[ -n "$rsdRel" && ! "$rsdRel" =~ [^A-Za-z0-9._/@+=,%~:-] ]]
}
# Redaction of files. Deployment assets are cached by path and content: the same file is usually in $deploy, in the
# userContent of the SASDeployment files and of their backups, and in the cluster.
function removeSensitiveData {
    local rsdFile rsdRel rsdCache rsdMsg crc size rest i rsdCands=() rsdSums=()
    local -A rsdSum rsdNoCache
    for rsdFile in "$@"; do rsdAssetPath "$rsdFile" && [[ -s "$rsdFile" ]] && rsdCands+=("$rsdFile"); done
    if [[ ${#rsdCands[@]} -gt 0 ]]; then
        # Not for SASDeployment files: their redaction depends on where they are (userContent isn't expanded twice)
        while IFS= read -r rsdFile; do rsdNoCache[$rsdFile]=1; done < <(grep -lE '^[[:space:]-]*kind:[[:space:]]*SASDeployment[[:space:]]*$' "${rsdCands[@]}" 2>> $logfile)
        while read -r crc size rest; do rsdSums+=("${crc}_${size}"); done < <(cksum "${rsdCands[@]}" 2>> $logfile)
        if [[ ${#rsdSums[@]} -eq ${#rsdCands[@]} ]]; then
            for (( i = 0; i < ${#rsdCands[@]}; i++ )); do rsdSum[${rsdCands[i]}]="${rsdSums[i]}"; done
        fi
    fi
    for rsdFile in "$@"; do
        rsdCache=''
        if [[ -n "${rsdSum[$rsdFile]}" && -z "${rsdNoCache[$rsdFile]}" ]] && rsdAssetPath "$rsdFile"; then
            # One flat directory: <cksum>#<path, with # instead of />, # isn't allowed in the paths cached
            rsdCache="$TEMPDIR/.get-k8s-info/redacted/${rsdSum[$rsdFile]}#${rsdRel//\//#}"
            if [[ ${#rsdRel} -gt 200 ]]; then rsdCache=''; fi
            if [[ -n "$rsdCache" && -f "$rsdCache" ]] && cp -f "$rsdCache" "$rsdFile" 2>> $logfile; then
                rsdMsg="        - Removing sensitive data from ${rsdFile#*/*/*/}"
                printf '%s\n' "$rsdMsg"; printf '%s\n' "$rsdMsg" >> $logfile
                continue
            fi
        fi
        removeSensitiveDataFiles "$rsdFile"
        # Only files redacted successfully are cached
        if [[ "$rsdFailed" -eq 1 || ! -f "$rsdFile" ]]; then continue; fi
        # Written under a temporary name first: background jobs share the cache
        if [[ -n "$rsdCache" && ! -d "${rsdCache%/*}" ]]; then mkdir -p "${rsdCache%/*}" 2>> $logfile; fi
        if [[ -n "$rsdCache" ]] && cp -f "$rsdFile" "$rsdCache.$BASHPID" 2>> $logfile; then
            mv -f "$rsdCache.$BASHPID" "$rsdCache" 2>> $logfile
        fi
    done
    if [[ -e "$TEMPDIR/.get-k8s-info/rsd.$BASHPID" ]]; then rm -f "$TEMPDIR/.get-k8s-info/rsd.$BASHPID"; fi
}
# --- Redaction of a file in memory ------------------------------------------------------------------------------------
# removeSensitiveDataFiles reads each file once into rsdLines and works on it in memory; only the steps that need the
# file itself (sed, kustomization literals, SASDeployment) get it written first (rsdFlush) and read it back (rsdLoad).
# rsdOut is the file the redacted lines are written to (a scratch file for the steps below, the file itself at the end).
# (read as before, not mapfile: read drops NUL bytes, mapfile ends the line at the first one)
function rsdLoad {
    local p
    rsdLines=(); rsdDirty=0; rsdJoined=''
    while IFS="" read -r p || [ -n "$p" ]; do rsdLines+=("$p"); done < "$file"
}
function rsdFlush {
    if [[ $rsdDirty -eq 1 ]]; then printf '%s\n' "${rsdLines[@]}" > "$file" 2>> $logfile; rsdDirty=0; fi
}
# rsdJoined: all the lines, each one between new lines, to look for a line with a pattern
function rsdJoin {
    if [[ -z "$rsdJoined" ]]; then printf -v rsdJoined '\n%s' "${rsdLines[@]}"; rsdJoined+=$'\n'; fi
}
# Print lines $1 to $2 of rsdLines (as 'sed -n $1,$2p')
function rsdRange {
    local a="$1" b="$2"
    if [[ $a -lt 1 || $b -lt 1 ]]; then return; fi
    if [[ $b -lt $a ]]; then b=$a; fi
    if [[ $a -gt ${#rsdLines[@]} ]]; then return; fi
    printf '%s\n' "${rsdLines[@]:a-1:b-a+1}" >> "$rsdOut" 2>> $logfile
}
# Redact the documents of a kind ($1: Secret, SecretGenerator or PatchTransformer) of a multi-document YAML file.
# A document starts at the '---' line before 'kind: <kind>' and ends at the next '---' line.
function rsdPhase {
    local kind="$1" j n starts=() ends=() eLine=() eKind=() a cnt
    if [[ "${rsdLines[0]}" != '---' ]]; then rsdLines=('---' "${rsdLines[@]}"); fi
    if [[ "${rsdLines[${#rsdLines[@]}-1]}" != '---' ]]; then rsdLines+=('---'); fi
    # '---' and 'kind: <kind>' lines, then the '---' lines right before and right after the 'kind' lines
    n=${#rsdLines[@]}
    for (( j = 0; j < n; j++ )); do
        if [[ "${rsdLines[j]}" == '---' ]]; then eLine+=($((j + 1))); eKind+=(0)
        elif [[ "${rsdLines[j]}" == "kind: $kind" ]]; then eLine+=($((j + 1))); eKind+=(1); fi
    done
    n=${#eLine[@]}
    for (( j = 0; j < n; j++ )); do
        [[ ${eKind[j]} -eq 1 ]] || continue
        if [[ $j -gt 0 && ${eKind[j-1]} -eq 0 ]]; then starts+=("${eLine[j-1]}"); fi
        if [[ $j -lt $((n - 1)) && ${eKind[j+1]} -eq 0 ]]; then ends+=("${eLine[j+1]}"); fi
    done
    : > "$rsdOut"
    rsdRange 1 $(( ${starts[0]:-0} - 1 ))
    i=0
    while [ $i -lt ${#starts[@]} ]
    do
        if [[ $i -gt 0 && ${starts[i]} -gt ${ends[i-1]} ]]; then
            # Preserve documents located between this document and the previous one
            printf '%s\n' "---" >> "$rsdOut" 2>> $logfile
            if [[ $(( starts[i] - 1 )) -ge $(( ends[i-1] + 1 )) ]]; then rsdRange $(( ends[i-1] + 1 )) $(( starts[i] - 1 )); fi
        fi
        printf '%s\n' "---" >> "$rsdOut" 2>> $logfile
        # Lines of the document, without the '---' lines (as 'sed -n')
        a=$(( starts[i] + 1 )); cnt=0
        if [[ -n "${ends[i]}" && ${ends[i]} -gt 1 ]]; then
            cnt=$(( ends[i] - 1 - a + 1 )); if [[ $cnt -lt 1 ]]; then cnt=1; fi
        fi
        case "$kind" in
        Secret)
            isSensitive='false'
            secretName=''
            for p in "${rsdLines[@]:a-1:cnt}"
            do
                if [[ $isSensitive == 'true' ]]; then
                    if [[ ${p::2} == '  ' && ! ${p} =~ 'SAS_LICENSE' && ${secretName} != 'sas-viya' ]]; then
                        if [[ ${p:2:1} != ' ' ]]; then
                            printf "%s: '%s'\n" "${p%%:*}" '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                        fi
                    else
                        isSensitive='false'
                        if [ "${p}" != '---' ]; then printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile; fi
                    fi
                else
                    if [ "${p}" != '---' ]; then printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile; fi
                    if [[ "${p}" == '  name: '* ]]; then secretName="${p##*: }"; fi
                    if [[ "${p}" == 'data:'* || "${p}" == 'stringData:'* ]]; then isSensitive='true'; fi
                fi
            done
            ;;
        SecretGenerator)
            isSensitive='false'
            isCertificate='false'
            for p in "${rsdLines[@]:a-1:cnt}"
            do
                if [[ $isSensitive == 'true' ]]; then
                    if [[ "${p}" != '- |' ]]; then
                        if [[ "${p}" =~ '=' && $isCertificate == 'false' && ! "${p}" =~ 'SAS_LICENSE' ]]; then
                            printf '%s=%s\n' "${p%%=*}" '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                            if [[ "${p}" =~ '-----BEGIN' ]]; then
                                isCertificate='true'
                            fi
                        elif [[ "${p}" =~ '-----END' ]]; then
                            isCertificate='false'
                        elif [[ "${p:1:1}" != ' ' || "${p}" =~ 'SAS_LICENSE' ]]; then
                            isSensitive='false'
                            printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                        fi
                    else
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    fi
                else
                    printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    if [[ "${p}" == 'literals:'* ]]; then isSensitive='true'; fi
                fi
            done
            ;;
        PatchTransformer)
            isSensitive='false'
            inTarget='false'
            for p in "${rsdLines[@]:a-1:cnt}"
            do
                if [[ "${p}" == 'target:' ]]; then
                    inTarget='true'
                fi
                if [[ $inTarget == 'true' && "${p}" == '  kind: Secret' ]]; then
                    isSensitive='true'
                fi
            done
            yamlSkip=-1
            for p in "${rsdLines[@]:a-1:cnt}"
            do
                # Skip the remaining lines of a multi-line value that was removed
                if yamlSkipValueLine "${p}"; then continue; fi
                if [[ $isSensitive == 'true' && "${p}" =~ 'value:' ]]; then
                    yamlRedactValue "${p}"
                else
                    printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                fi
            done
            ;;
        esac
        i=$[ $i + 1 ]
    done
    printf '%s\n' "---" >> "$rsdOut" 2>> $logfile
    if [[ ${#ends[@]} -gt 0 ]]; then rsdRange $(( ends[${#ends[@]}-1] + 1 )) ${#rsdLines[@]}; fi
    mapfile -t rsdLines < "$rsdOut"
    rsdDirty=1; rsdJoined=''
}
rsdReGen=$'\n''#?[[:space:]]*secretGenerator:'
rsdReSas=$'\n''[[:space:]-]*kind:[[:space:]]*SASDeployment[[:space:]]*'$'\n'
rsdReAsset='.get-k8s-info.tmp..{10}/assets/'
# Keys that hold the name of a Kubernetes Secret or a setting, not a secret (upper case, '_' for other separators)
rsdNameKeys='TLS_SECRET|PULL_SECRET|PULL_SECRETS|LICENSE_SECRET|SECRET_NAME|CREDENTIALS_SOURCE|CLEANUP_SECRETS|TLSSECRET|PULLSECRET|PULLSECRETS|SECRETNAME'

function removeSensitiveDataFiles {
    local rsdFile rsdSafe rsdFlag=() rsdIdx
    for rsdFile in "$@"; do
        file="$rsdFile"; rsdFailed=0
        # Paths with spaces or special characters: redact the file under a safe name, then put it back
        if [[ "${file#$TEMPDIR/}" =~ [^A-Za-z0-9._/@+=,%~:-] && -f "$file" ]]; then
            if [[ "${file#$TEMPDIR/}" == */assets/* || "${file#$TEMPDIR/}" == assets/* ]]; then
                rsdSafe="$TEMPDIR/${file#$TEMPDIR/}"; rsdSafe="${rsdSafe%%/assets/*}/assets/.get-k8s-info-safe"
            else
                rsdSafe="$TEMPDIR/.get-k8s-info/safe"
            fi
            mkdir -p "$rsdSafe" 2>> $logfile
            rsdSafe="$rsdSafe/$(basename "$file" | tr -c 'A-Za-z0-9._@+=,%~:\n-' '_')"
            if mv -f "$file" "$rsdSafe" 2>> $logfile; then
                removeSensitiveData "$rsdSafe"
                mv -f "$rsdSafe" "$rsdFile" 2>> $logfile
            fi
            rmdir "${rsdSafe%/*}" 2> /dev/null
            continue
        fi
        rsdMsg="        - Removing sensitive data from ${file#*/*/*/}"
        printf '%s\n' "$rsdMsg"; printf '%s\n' "$rsdMsg" >> $logfile
        isSensitive='false'
        # SASDeployment custom resources have a dedicated function
        if [[ -s "$file" && ( "$file" == */describe/sasdeployments.txt || "$file" == */yaml/sasdeployments.yaml || "$file" == */json/sasdeployments.json ) ]]; then
            redactSasDeployment "$file"
            continue
        fi
        # If file isn't empty
        if [ -s "$file" ]; then
            rsdLoad
            # Files collected read-only (tar keeps the permissions from $deploy) are made writable, or else replaced by a
            # new file: the redacted content is written to the file itself
            if [[ ! -w "$file" ]]; then
                chmod u+w "$file" 2>> $logfile
                if [[ ! -w "$file" ]]; then
                    [[ -w "${file%/*}" ]] || chmod u+w "${file%/*}" 2>> $logfile
                    rm -f "$file" 2>> $logfile; rsdDirty=1
                fi
            fi
            rsdOut="$TEMPDIR/.get-k8s-info/rsd.$BASHPID"
            if [[ ! -d "$TEMPDIR/.get-k8s-info" ]]; then rsdOut="$file.parsed"; fi
            # If file is part of the deployment assets
            isAsset='false'
            if [[ "$file" =~ $rsdReAsset ||  "$file" == "$TEMPDIR/.get-k8s-info/usercontent/"*/assets/* ]]; then
                isAsset='true'
                # Secrets, SecretGenerators and PatchTransformers: see rsdPhase
                rsdJoin
                if [[ "$rsdJoined" == *$'\nkind: Secret\n'* ]]; then rsdPhase Secret; fi
                rsdJoin
                if [[ "$rsdJoined" == *$'\nkind: SecretGenerator\n'* ]]; then rsdPhase SecretGenerator; fi
                rsdJoin
                if [[ "$rsdJoined" == *$'\nkind: PatchTransformer\n'* ]]; then rsdPhase PatchTransformer; fi
                # If file contains a secretGenerator section (e.g. kustomization.yaml)
                rsdJoin
                if [[ "$rsdJoined" =~ $rsdReGen ]]; then
                    rsdFlush; redactSecretGeneratorLiterals $file; rsdLoad
                fi
                # If file contains a SASDeployment (e.g. sasdeployment.yaml): userContent repeats all the deployment assets
                if [[ ${file##*/} == *.yaml || ${file##*/} == *.yml ]] && { rsdJoin; [[ "$rsdJoined" =~ $rsdReSas ]]; }; then
                    rsdFlush; redactSasDeployment $file asset; rsdLoad
                fi
            fi
            # Redact sensitive JSON values, keeping the rest of the line
            # (e.g. configurationservice/configurations/<uuid>={..."relyingPartySecret": "..."...})
            if [ ${file##*/} == 'sas-consul-server_sas-bootstrap-config_kv_read.txt' ]; then
                rsdFlush; sed -i -E "${jsonSensitiveSed[@]}" $file 2>> $logfile; rsdLoad
            elif [[ $isAsset == 'true' && ${file##*/} == *.json ]]; then
                rsdFlush; sed -i -E "${jsonSensitiveSed[@]}" "${embeddedCredSed[@]}" $file 2>> $logfile; rsdLoad
            fi
            inSecretData='false'
            yamlSkip=-1
            tfSkip=''
            tfDepth=0
            propSkip='false'
            propFileIsSecret='false'
            fileNameLower="${file##*/}"; fileNameLower="${fileNameLower,,}"
            if [[ "${fileNameLower}" == *secret* ]]; then propFileIsSecret='true'; fi
            # The redacted lines replace the content of the file (read in rsdLines)
            rsdOut="$file"
            if ! { : > "$file"; } 2>> $logfile; then
                rm -f "$file" 2>> $logfile
                rsdFailed=1
                printf 'WARNING: %s could not be redacted and was removed from the output\n' "${file#$TEMPDIR/}" | tee -a $logfile >&2
                continue
            fi
            # YAML files: a flag per line, from the whole document (kustomize writes 'kind' after 'data'):
            #   c  ConfigMap document (one 'kind: ConfigMap' line): kept. Sensitive data doesn't belong in a ConfigMap, it
            #      must be noticed (and its values are often names, e.g. of a Secret)
            #   r  value to redact: a key ending with a sensitive word, in any case (clientSecret, api_token), or the 'value'
            #      next to a 'name' (environment variable) or 'path' (JSON patch) that names something sensitive
            #   k  kept: 'name' and 'path' lines (names, not secrets)
            rsdFlag=()
            if [[ ${file##*/} == *.yaml || ${file##*/} == *.yml ]]; then
                mapfile -t rsdFlag < <(printf '%s\n' "${rsdLines[@]}" | LC_ALL=C awk -v names="$rsdNameKeys" '
                    function lc(x) { return tolower(x) }
                    # Names of a Secret or settings, not secrets (as redactPropertiesLine)
                    function isName(k,  u) { u = toupper(k); gsub(/[^A-Z0-9]/, "_", u); return u ~ ("(" names ")$") }
                    function sensKey(k,  l) { l = lc(k); gsub(/[^a-z0-9]/, "", l)
                        return l ~ /(secret|password|passwd|pwd|token|credentials?)(key|value)?$/ && !isName(k) }
                    # A name ending with a sensitive word (a value in the middle, e.g. ..._TOKEN_DIR, is a location)
                    function sensName(v) { return sensKey(v) }
                    function out(  j) { for (j = 1; j <= n; j++) print ((nk == 1 && cm) ? "c" : (fl[j] != "" ? fl[j] : "-")); n = nk = cm = 0; delete fl; delete blk; flushBlocks() }
                    function flushBlocks(  id) {
                        for (id in vline) if (sens[id]) fl[vline[id]] = "r"
                        delete vline; delete sens
                    }
                    /^---([ \t].*)?\r?$/ { flushBlocks(); out(); print "-"; next }
                    {
                        n++; l = $0; sub(/\r$/, "", l)
                        if (l ~ /^kind:/) { nk++; if (l ~ /^kind:[ \t]*["\047]?ConfigMap["\047]?[ \t]*(#.*)?$/) cm = 1 }
                        if (l ~ /^[ \t]*(#|$)/) next
                        match(l, /^ */); c = RLENGTH; rest = substr(l, c + 1); dash = 0
                        while (rest ~ /^- +/) { match(rest, /^- +/); c += RLENGTH; rest = substr(rest, RLENGTH + 1); dash = 1 }
                        # Mappings deeper than this line ended; a list item starts a new one
                        for (k in blk) if (k + 0 > c || (dash && k + 0 == c)) delete blk[k]
                        if (!(c in blk)) blk[c] = ++ids
                        id = blk[c]
                        if (!match(rest, /^("[^"]*"|\047[^\047]*\047|[^ :#"\047][^:]*):([ \t]|$)/)) next
                        key = substr(rest, 1, RLENGTH); sub(/:[ \t]*$/, "", key); gsub(/^["\047]|["\047]$/, "", key)
                        val = substr(rest, RLENGTH + 1); sub(/^[ \t]+/, "", val); sub(/[ \t]+$/, "", val)
                        v = val; gsub(/^["\047]|["\047]$/, "", v)
                        # name and path hold names: kept, even with a sensitive word (e.g. ..._SECRET_NAME)
                        if (key == "name" && val != "") { fl[n] = "k"; if (sensName(v)) sens[id] = 1 }
                        else if (key == "path" && v ~ /^\//) { fl[n] = "k"; if (sensName(substr(v, match(v, /[^\/]*$/)))) sens[id] = 1 }
                        else if (key == "value") vline[id] = n
                        else if (val != "" && val !~ /^(true|false|\{\{ sensitive data removed \}\}|.\{\{ sensitive data removed \}\}.)$/ && sensKey(key)) fl[n] = "r"
                    }
                    END { flushBlocks(); out() }')
            fi
            rsdIdx=-1
            for p in "${rsdLines[@]}"
            do
                rsdIdx=$((rsdIdx + 1))
                if [ ${file##*/} == 'sas-consul-server_sas-bootstrap-config_kv_read.txt' ]; then
                    # New key
                    if [[ "${p}" =~ 'config/' || "${p}" =~ 'configurationservice/' ]]; then
                        isSensitive='false'
                        isCertificate='false'
                        if [[ "${p}" =~ '-----BEGIN' || "${p}" =~ 'password=' || "${p}" =~ 'Secret=' ]]; then
                            isSensitive='true'
                            if [[ "${p}" =~ '-----BEGIN' ]]; then
                                isCertificate='true'
                            fi
                            printf '%s=%s\n' "${p%%=*}" '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                        elif [[ "${p}" =~ 'pwd=' ]] ;then
                            printf '%s%s%s\n' "${p%%pwd*}" 'pwd={{ sensitive data removed }};' "$(cut -d ';' -f2- <<< ${p##*pwd=})" >> "$rsdOut" 2>> $logfile
                        else
                            printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                        fi
                    elif [[ "${p::6}" != 'config' ]]; then
                        # Multi-line value
                        isSensitive='false'
                        p_lower="${p,,}"
                        if [[ "${p_lower}" =~ 'password' || "${p_lower}" =~ 'pass' || "${p_lower}" =~ 'pwd' || "${p_lower}" =~ 'secret' || "${p_lower}" =~ 'token' ]]; then
                            printf '%s\n' '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                        elif [ $isCertificate == 'true' ]; then
                            if [[ "${p}" =~ '-----END' ]]; then
                                isCertificate='false'
                            fi
                        else
                            printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                        fi
                    elif [ $isSensitive == 'false' ]; then
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    fi
                elif [ ${file##*/} == 'terraform.tfvars' ]; then
                    # Skip the remaining lines of a multi-line value that was removed (map, list or heredoc)
                    if [[ -n "${tfSkip}" ]]; then
                        if [[ "${tfSkip}" == '<<'* ]]; then
                            if [[ "${p}" =~ ^[[:space:]]*"${tfSkip#<<}"[[:space:]]*$ ]]; then tfSkip=''; fi
                        else
                            tfDepth=$(( tfDepth + $(tr -cd '{[' <<< "${p}" | wc -c) - $(tr -cd '}]' <<< "${p}" | wc -c) ))
                            if [[ $tfDepth -le 0 ]]; then tfSkip=''; fi
                        fi
                        continue
                    fi
                    if [[ ( "${p}" =~ 'secret' || "${p}" =~ 'password' ) && "${p}" == *=* ]]; then
                        tfKey="${p%%=*}"; tfKey="${tfKey%"${tfKey##*[![:space:]]}"}"
                        tfValue="${p#*=}"; tfValue="${tfValue#"${tfValue%%[![:space:]]*}"}"
                        printf '%s = "%s"\n' "${tfKey}" '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                        if [[ "${tfValue}" =~ ^\<\<-?[[:space:]]*([A-Za-z0-9_]+) ]]; then
                            tfSkip="<<${BASH_REMATCH[1]}"
                        elif [[ "${tfValue}" == [\{\[]* ]]; then
                            tfDepth=$(( $(tr -cd '{[' <<< "${tfValue}" | wc -c) - $(tr -cd '}]' <<< "${tfValue}" | wc -c) ))
                            if [[ $tfDepth -gt 0 ]]; then tfSkip='brackets'; fi
                        fi
                    else
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    fi
                elif [[ ${file##*/} =~ 'ansible-vars.yaml' ]]; then
                    # Skip the remaining lines of a multi-line value that was removed
                    if yamlSkipValueLine "${p}"; then continue; fi
                    if [[ ( "${p}" =~ 'SECRET' || "${p}" =~ 'PASSWORD' || "${p}" =~ 'password:' ) && "${p}" == *:* ]]; then
                        yamlRedactValue "${p}"
                    else
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    fi
                elif [[ $isAsset == 'true' && ( ${file##*/} == *.properties || ${file##*/} == *.env ) ]]; then
                    redactPropertiesLine "${p}"
                elif [[ $isAsset == 'true' && ${file##*/} == *.json ]]; then
                    # Already redacted by sed before the loop
                    printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                elif [[ ${file} == */describe/secrets.txt ]]; then
                    # 'kubectl describe secret' prints only the size of each key, except for the 'token' key of
                    # service account token secrets, whose value is printed in full. Redact any value that isn't a size.
                    if [[ $inSecretData == 'true' ]]; then
                        if [[ -z "${p}" || "${p}" == 'Name:'* ]]; then
                            inSecretData='false'
                            printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                        elif [[ "${p}" =~ ^([^:]+:[[:space:]]*)(.*)$ ]]; then
                            secretDataKey="${BASH_REMATCH[1]}"
                            if [[ "${BASH_REMATCH[2]}" =~ ^[0-9]+\ bytes$ ]]; then
                                printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                            else
                                printf '%s%s\n' "${secretDataKey}" '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                            fi
                        else
                            printf '%s\n' '{{ sensitive data removed }}' >> "$rsdOut" 2>> $logfile
                        fi
                    else
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                        if [[ "${p}" == '====' && $inSecretData == 'header' ]]; then
                            inSecretData='true'
                        elif [[ "${p}" == 'Data' ]]; then
                            inSecretData='header'
                        else
                            inSecretData='false'
                        fi
                    fi
                elif [[ ${file##*/} == 'tasks' || ${file##*/} == 'kubectl_errors.log' ]]; then
                    if [[ "${p}" =~ 'Authorization: ' ]]; then
                        printf "%s'Authorization: %s'%s\n" "${p%%\'*}" '{{ sensitive data removed }}' "${p##*\'}" >> "$rsdOut" 2>> $logfile
                    else
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    fi
                else # All other files, including YAML
                    # Skip the remaining lines of a multi-line value that was removed
                    if yamlSkipValueLine "${p}"; then continue; fi
                    # A document separator ('---', also with CRLF line endings) ends a removed value
                    if [[ "${p}" =~ ':' || "${p}" =~ ^---[[:space:]]*$ ]]; then
                        isSensitive='false'
                        # Check for Certificates or HardCoded Passwords (not in ConfigMaps; see rsdFlag)
                        if [[ "${rsdFlag[rsdIdx]}" == 'r' ]] || { [[ "${rsdFlag[rsdIdx]}" != [ck] ]] && [[ "${p}" =~ '-----BEGIN '  || "${p}" =~ 'PASSWORD'  || "${p}" =~ 'SECRET' || $p =~ 'ssword: ' ]]; }; then
                            isSensitive='true'
                            yamlRedactValue "${p}"
                        else
                            printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                        fi
                    # Print only if not sensitive
                    elif [ $isSensitive == 'false' ]; then
                        printf '%s\n' "${p}" >> "$rsdOut" 2>> $logfile
                    fi
                fi
            done
            if [[ -e "$file.parsed" ]]; then rm -f "$file.parsed" 2>> $logfile; fi
        fi
    done
}
# --- Master report: reports/get-k8s-info-report.md and reports/json/get-k8s-info-report.json --------------------------
# One view of the reports of the bundle: the findings of the assets validation and upgrade checks reports, the
# environment details of each Viya namespace, and links to the other reports. Built from the records of these reports
# (see ucReportSplit and envRecord), never from their text; the format of the JSON files is in docs/report-format.md.
# shellcheck disable=SC2016  # an awk program: $ is awk's
# Environment details of a namespace (see envRecord) as records of the master report: E <namespace> <group> <label> <value> <key>
ucEnvAwk='
FNR == 1 { ns = FILENAME; sub(/\.tsv$/, "", ns); sub(/^.*\//, "", ns) }
{ n = split($0, q, "\t"); grp = (q[2] == "kubernetes" ? "Kubernetes Cluster" : "Viya Environment") }
q[1] == "F" { v = q[5]; sub(/^ +/, "", v); sub(/ +$/, "", v); if (q[4] != "") last = q[4]; if (v != "") print "E\t" ns "\t" grp "\t" last "\t" v "\t" q[3] }
q[1] == "L" { print "E\t" ns "\t" grp "\t\t" q[4] "\t" q[3] }
'
# Escaping and the JSON and Markdown writers ($1: records file). Values come from the cluster and $deploy: JSON
# strings are escaped (quotes, backslashes, control characters), and Markdown text is escaped so that a value can't
# add HTML, links or formatting.
ucMasterOut='
function jstr(s,   r, i, c) {
    gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/[\035\036]/, "\\n", s); gsub(/\034/, "; ", s); gsub(/\t/, "\\t", s)
    r = ""; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (c < " ") r = r sprintf("\\u%04x", ord[c]); else r = r c }
    return "\"" r "\""
}
# Markdown: no HTML (< and &), no code, emphasis, links or table cells from a value; the rest stays readable as text
function md(s,   r, i, c) {
    gsub(/\\/, "\\\\", s); gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s)
    gsub(/[`*\[\]|]/, "\\\\&", s)
    r = ""; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); r = r (c >= " " ? c : (c == "\035" ? " " : "")) }
    return r
}
BEGIN { for (i = 1; i < 32; i++) ord[sprintf("%c", i)] = i; FS = "\t" }
'
# reports/json/<report>.json from the records of a report ($1: assets-validation, upgrade-checks; see ucReportSplit)
function ucReportJson {
    mkdir -p "$TEMPDIR/reports/json"
    LC_ALL=C awk -v rep="$1" -v gen="$version" -v when="$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ucMasterOut"'
        { r[NR] = $0 }
        $1 == "X" && $2 != "step" { val[$2] = $3 }
        $1 == "F" { cnt[$5]++ }
        $1 == "N" { vcnt[$5]++ }
        # Findings of a section or release (without the notes, listed on their own)
        function findings(sec, pad,   i, x, n) { printf "["; n = 0
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "F" || x[3] != sec || x[8] ~ /^note-/) continue
                printf "%s\n%s  {\"code\": %s, \"severity\": %s, \"file\": %s, \"context\": %s, \"text\": %s}", (n++ ? "," : ""), pad, jstr(x[8]), jstr(x[5]), jstr(x[9]), jstr(x[4]), jstr(x[7]) }
            printf "%s]", (n ? "\n" pad : "") }
        function strs(k, f,   i, x, n) { printf "["; n = 0; for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] == k && (k != "X" || x[2] == "step")) printf "%s%s", (n++ ? ", " : ""), jstr(x[f]) } printf "]" }
        END {
            printf "{\n  \"schema\": 1,\n  \"report\": %s,\n  \"generator\": %s,\n  \"generated\": %s,\n", jstr(rep), jstr(gen), jstr(when)
            printf "  \"counts\": {\"error\": %d, \"warning\": %d, \"info\": %d, \"ok\": %d},\n", cnt["error"], cnt["warning"], cnt["info"], cnt["ok"]
            if (rep == "assets-validation") {
                printf "  \"deploy\": %s,\n  \"filesUsed\": %d,\n  \"namespace\": %s,\n  \"clusterRelease\": %s,\n  \"deployRelease\": %s,\n", jstr(val["deploy"]), val["filesUsed"], jstr(val["namespace"]), jstr(val["clusterRelease"]), jstr(val["deployRelease"])
                printf "  \"sections\": ["; ns = 0
                for (a = 1; a <= NR; a++) { split(r[a], y, "\t"); if (y[1] != "A") continue
                    printf "%s\n    {\"key\": %s, \"title\": %s, \"findings\": ", (ns++ ? "," : ""), jstr(y[2]), jstr(y[3]); findings(y[3], "    "); printf "}" }
                printf "%s]\n}\n", (ns ? "\n  " : ""); exit
            }
            printf "  \"notes\": {\"applies\": %d, \"check\": %d, \"notApplicable\": %d},\n", vcnt["applies"], vcnt["check"], vcnt["not-applicable"]
            printf "  \"header\": {"; nh = 0; pk = ""
            for (a = 1; a <= NR; a++) { split(r[a], y, "\t"); if (y[1] != "U") continue
                if (y[4] == pk) printf ", %s", jstr(y[3]); else printf "%s\n    %s: [%s", (nh++ ? "]," : ""), jstr(y[4]), jstr(y[3]); pk = y[4] }
            printf "%s},\n", (nh ? "]\n  " : "")
            printf "  \"path\": {\"from\": %s, \"to\": %s, \"inProgress\": %s, \"steps\": ", jstr(val["from"]), jstr(val["to"]), (val["updateInProgress"] == 1 ? "true" : "false")
            strs("X", 3); printf ", \"messages\": "; strs("P", 2); printf ", \"findings\": "; findings("Update path", "  "); printf "},\n  \"releases\": ["; ns = 0
            for (a = 1; a <= NR; a++) { split(r[a], y, "\t"); if (y[1] != "S") continue
                printf "%s\n    {\"version\": %s, \"updateStep\": %s, \"notes\": [", (ns++ ? "," : ""), jstr(y[2]), (y[3] == 1 ? "true" : "false"); nn = 0
                for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "N" || x[2] != y[2]) continue
                    printf "%s\n      {\"kind\": %s, \"title\": %s, \"verdict\": %s, \"reason\": %s, \"link\": %s}", (nn++ ? "," : ""), jstr(x[3]), jstr(x[4]), jstr(x[5]), jstr(x[6]), jstr(x[7]) }
                printf "%s], \"findings\": ", (nn ? "\n    " : ""); findings("Release " y[2], "    "); printf "}" }
            printf "%s]\n}\n", (ns ? "\n  " : "")
        }' "$TEMPDIR/.get-k8s-info/records/$1.tsv" > "$TEMPDIR/reports/json/$1.json" 2>> "$logfile"
    ucUtf8 "$TEMPDIR/reports/json/$1.json"
}
# Valid UTF-8 for the JSON files (invalid bytes from the collected data are dropped)
function ucUtf8 {
    if command -v iconv > /dev/null 2>&1; then iconv -f UTF-8 -t UTF-8 -c "$1" > "$1.u" 2>> "$logfile"; if [[ -s "$1.u" ]]; then cat "$1.u" > "$1"; fi; rm -f "$1.u"; fi
}
function masterReport {
    local base="$TEMPDIR/reports/get-k8s-info-report" json="$TEMPDIR/reports/json/get-k8s-info-report.json" recs="$TEMPDIR/.get-k8s-info/master.tsv" f envs=() missing=""
    echo "  - Generating the master report (reports/get-k8s-info-report.md and reports/json)" | tee -a "$logfile"
    for f in "$TEMPDIR"/.get-k8s-info/environment/*.tsv; do [[ -s "$f" ]] && envs+=("$f"); done
    # Viya namespaces collected without environment details
    for f in "${viyans[@]}"; do
        if [[ " ${namespaces[*]} " == *" $f "* && ! -s "$TEMPDIR/.get-k8s-info/environment/$f.tsv" && " $missing " != *" $f "* ]]; then missing="${missing:+$missing }$f"; fi
    done
    mkdir -p "$TEMPDIR/reports/json"
    {
        if [[ ${#envs[@]} -gt 0 ]]; then LC_ALL=C awk "$ucEnvAwk" "${envs[@]}"; fi
        for f in assets-validation upgrade-checks; do if [[ -f "$TEMPDIR/.get-k8s-info/records/$f.tsv" ]]; then cat "$TEMPDIR/.get-k8s-info/records/$f.tsv"; fi; done
    } > "$recs" 2>> "$logfile"
    ucUtf8 "$recs"
    ( cd "$TEMPDIR/reports" && for f in * json/*; do [[ -f "$f" && "${f##*/}" != get-k8s-info-report.* ]] && printf '%s\n' "$f"; done ) > "$recs.files"
    # JSON
    LC_ALL=C awk -v gen="$version" -v when="$(date -u +%Y-%m-%dT%H:%M:%SZ)" -v filesList="$recs.files" "$ucMasterOut"'
        function closeItem() { if (itemOpen) printf "]}"; itemOpen = 0 }
        function closeGrp() { closeItem(); if (grpOpen) printf "]}"; grpOpen = 0 }
        function closeNs() { closeGrp(); if (nsOpen) printf "]}"; nsOpen = 0 }
        { r[NR] = $0 }
        $1 == "F" { cnt[$5]++ }
        END {
            printf "{\n  \"schema\": 1,\n  \"generator\": %s,\n  \"generated\": %s,\n", jstr(gen), jstr(when)
            printf "  \"counts\": {\"error\": %d, \"warning\": %d, \"info\": %d, \"ok\": %d},\n", cnt["error"], cnt["warning"], cnt["info"], cnt["ok"]
            printf "  \"findings\": ["; n = 0
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "F") continue
                printf "%s\n    {\"report\": %s, \"section\": %s, \"context\": %s, \"severity\": %s, \"release\": %s, \"code\": %s, \"file\": %s, \"text\": %s}", (n++ ? "," : ""), jstr(x[2]), jstr(x[3]), jstr(x[4]), jstr(x[5]), jstr(x[6]), jstr(x[8]), jstr(x[9]), jstr(x[7]) }
            printf "%s],\n", (n ? "\n  " : "")
            # Environment details: namespaces, groups, fields ("value": its lines) and tables ("lines")
            printf "  \"environments\": ["; nsc = 0
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "E") continue
                if (!nsOpen || x[2] != pns) { closeNs(); printf "%s\n    {\"namespace\": %s, \"groups\": [", (nsc++ ? "," : ""), jstr(x[2]); nsOpen = 1; pns = x[2]; gc = 0 }
                if (!grpOpen || x[3] != pg) { closeGrp(); printf "%s{\"title\": %s, \"fields\": [", (gc++ ? ", " : ""), jstr(x[3]); grpOpen = 1; pg = x[3]; fc = 0 }
                key = (x[4] == "" ? "\002" : x[4])
                if (itemOpen && key == itemKey) { printf ", %s", jstr(x[5]); continue }
                closeItem(); printf "%s{\"key\": %s, \"label\": %s, \"%s\": [%s", (fc++ ? ", " : ""), jstr(x[6]), jstr(x[4]), (x[4] == "" ? "lines" : "value"), jstr(x[5]); itemOpen = 1; itemKey = key
            }
            closeNs(); printf "%s],\n", (nsc ? "\n  " : "")
            # Upgrade checks
            printf "  \"upgrade\": {\n    \"header\": ["; nh = 0; pl = ""
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "U") continue
                if (x[2] == pl) { printf ", %s", jstr(x[3]); continue }
                printf "%s{\"label\": %s, \"value\": [%s", (nh++ ? "]}, " : ""), jstr(x[2]), jstr(x[3]); pl = x[2] }
            printf "%s],\n    \"summary\": [", (nh ? "]}" : ""); np = 0
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] == "P") printf "%s%s", (np++ ? ", " : ""), jstr(x[2]) }
            printf "],\n    \"steps\": ["; ns = 0
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t")
                if (x[1] == "S") { printf "%s\n      {\"version\": %s, \"update_step\": %s, \"label\": %s, \"notes\": [", (ns++ ? "]}," : ""), jstr(x[2]), (x[3] ? "true" : "false"), jstr(x[4]); nn2 = 0 }
                if (x[1] == "N") printf "%s\n        {\"kind\": %s, \"title\": %s, \"verdict\": %s, \"reason\": %s, \"link\": %s}", (nn2++ ? "," : ""), jstr(x[3]), jstr(x[4]), jstr(x[5]), jstr(x[6]), jstr(x[7]) }
            printf "%s]\n  },\n", (ns ? "]}\n    " : "")
            # Other reports of the bundle (reports/)
            printf "  \"reports\": ["; nr = 0
            while ((getline l < filesList) > 0) printf "%s%s", (nr++ ? ", " : ""), jstr(l)
            printf "]\n}\n"
        }' "$recs" > "$json" 2>> "$logfile"
    # Markdown
    LC_ALL=C awk -v gen="$version" -v when="$(date '+%Y-%m-%d %H:%M:%S %Z')" -v filesList="$recs.files" -v missing="$missing" "$ucAwkTag$ucMasterOut"'
        # Only plain Markdown (no HTML, the only links are the ones to the documentation): the file is also read as text and in terminal viewers
        { r[NR] = $0 }
        $1 == "F" { cnt[$5]++ }
        # A finding as a list item (ind: indentation, lb: label), its lines as items below it. An object ("<kind>/<name>: ")
        # or a setting of the SAS Configurator for Open Source has its value on a line of its own
        function finding(x, ind, lb,   n, a, i, t, j, y) {
            t = x[7]
            if (x[8] ~ /^note-/) for (j = 1; j <= NR; j++) { split(r[j], y, "\t"); if (y[1] == "N" && y[2] == x[6] && index(t, y[4] ": ") == 1) { print ind "- " lb md(y[4]); reason(y[6], ind "  "); return } }
            n = split(t, a, "\036"); if (n > 1) sub(/:$/, "", a[1]); print ind "- " lb md(a[1])
            for (i = 2; i <= n; i++) {
                if (match(a[i], /^([A-Z][A-Za-z]+\/[^ :]+( \([^)]*\))?|(global|default)[A-Za-z0-9_]*\.[A-Za-z0-9_.]+): */)) {
                    t = substr(a[i], 1, RLENGTH); sub(/: *$/, "", t); print ind "  - " md(t); print ind "    - " md(substr(a[i], RLENGTH + 1))
                } else print ind "  - " md(a[i]) } }
        function reason(t, ind,   n, a, i) { n = split(t, a, "\034"); for (i = 1; i <= n; i++) print ind "- " md(upfirst(a[i])) }
        function label(sv) { return (sv == "ok" || sv == "info" ? "" : "**" toupper(sv) "** ") }
        # The releases of the upgrade checks have the layout of upgrade-checks.txt. Lines of a paragraph (from the item s of
        # the list a), each one on its own line (two spaces at the end)
        function para(a, s, n, ind,   i, t) { for (i = s; i <= n; i++) { t = a[i]; sub(/^ +/, "", t); gsub(/  +/, " ", t); print ind md(t) (i < n ? "  " : "") } }
        # A finding with its details: a paragraph below it, or a list of settings with their values (indented lines)
        function finding2(x,   n, a, i, j, lb) {
            lb = (x[5] == "ok" ? "" : (x[5] == "info" ? "INFO: " : "**" toupper(x[5]) "**: ")); n = split(x[10], a, "\036")
            if (n < 2) { print "- " lb md(x[7]); return }
            print "- " lb md(a[1]); print ""
            if (x[10] !~ /\036 /) { para(a, 2, n, "  "); print ""; return }
            for (i = 2; i <= n; i = j) { for (j = i + 1; j <= n && a[j] ~ /^ /; j++) continue
                print "  - " md(a[i]) (j > i + 1 ? "  " : ""); para(a, i + 1, j - 1, "    ") }
            print "" }
        # Findings of a release of the upgrade checks that are not about a note, the OK ones first
        function other(v,   j, y, hdr, p) { if (v == "") return
            for (p = 1; p <= 2; p++) for (j = 1; j <= NR; j++) { split(r[j], y, "\t"); if (y[1] == "F" && y[2] == "upgrade-checks" && y[6] == v && y[8] !~ /^note-/ && (y[5] == "ok") == (p == 1)) {
                if (!hdr++) { print ""; print "**Other findings:**"; print "" } finding2(y) } } }
        END {
            print "# get-k8s-info report"; print ""
            print "Generated by " md(gen) " on " md(when) ". This report brings together the reports of this bundle."
            print ""; print "## Summary"; print ""
            print "Errors: " cnt["error"] + 0 ", Warnings: " cnt["warning"] + 0 ", Information: " cnt["info"] + 0 ", OK: " cnt["ok"] + 0
            # By report and section, then by context
            for (s = 1; s <= 2; s++) { sv = (s == 1 ? "error" : "warning"); if (!cnt[sv]) continue
                print ""; print "### " (s == 1 ? "Errors" : "Warnings"); ps = ""
                for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "F" || x[5] != sv) continue
                    if (x[2] "\t" x[3] != ps) { ps = x[2] "\t" x[3]; print ""; print "**" md(x[2]) ", " md(x[3]) "**"; print ""; pc = "" }
                    if (x[4] != pc) { if (x[4] != "") print "- " md(x[4]); pc = x[4] }
                    finding(x, (x[4] != "" ? "  " : ""), "") } }
            # Environment details
            print ""; print "## Environment details"; pns = ""
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "E") continue
                if (x[2] != pns) { if (intab) { print "```"; intab = 0 } print ""; print "### Namespace " md(x[2]); pns = x[2]; pg = "" }
                if (x[3] != pg) { if (intab) { print "```"; intab = 0 } print ""; print "**" md(x[3]) "**"; print ""; print "| | |"; print "|---|---|"; pg = x[3]; pl = "" }
                if (x[4] == "") { if (!intab) { print ""; print "```"; intab = 1 } gsub(/`/, "\047", x[5]); print x[5]; continue }
                if (intab) { print "```"; intab = 0; print ""; print "| | |"; print "|---|---|" }
                print "| " (x[4] == pl ? "" : md(x[4])) " | " md(x[5]) " |"; pl = x[4]
            }
            if (intab) print "```"
            if (missing != "") { print ""; print "The environment details of these Viya namespaces were not collected: " md(missing) "." }
            else if (pns == "") { print ""; print "No Viya namespace collected." }
            # Assets validation
            print ""; print "## Assets validation"; ps = ""
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "F" || x[2] != "assets-validation") continue
                if (x[3] != ps) { print ""; print "### " md(x[3]); print ""; ps = x[3]; pc = "" }
                if (x[4] != pc) { if (x[4] != "") print "- " md(x[4]); pc = x[4] }
                finding(x, (x[4] != "" ? "  " : ""), label(x[5])) }
            # Upgrade checks
            print ""; print "## Upgrade checks"; print ""
            pl = ""; for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "U") continue
                if (pl == "") { print "| | |"; print "|---|---|" } print "| " (x[2] == pl ? "" : md(x[2])) " | " (x[4] == "rulesUpTo" ? "up to " : "") md(x[3]) " |"; pl = x[2] }
            hdr = 0; for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] != "P") continue
                if (!hdr++) { print ""; print "### Upgrade path" } print ""
                # The releases of a path on a line of their own
                j = index(x[2], ": "); if (j && index(x[2], " -> ")) { print md(substr(x[2], 1, j)); print ""; print "- " md(substr(x[2], j + 2)) } else print md(x[2]) }
            hdr = 0
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t"); if (x[1] == "F" && x[2] == "upgrade-checks" && x[6] == "") { if (!hdr++) print ""; finding(x, "", label(x[5])) } }
            for (i = 1; i <= NR; i++) { split(r[i], x, "\t")
                if (x[1] == "S") { other(cv); print ""; print "### Release " md(x[2]) " (" md(x[4]) ")"; cv = x[2]; pk = "" }
                if (x[1] == "N") {
                    if (x[5] != pk) { print ""; print "**" (x[5] == "applies" ? "Applies to this deployment" : (x[5] == "check" ? "Check manually" : "Doesn\047t apply")) ":**"; print ""; pk = x[5]; pd = "" }
                    if (x[3] != pd) { print "- [" x[3] "]"; print ""; pd = x[3] }
                    t = md(x[4]); if (x[7] ~ /^https:\/\/[A-Za-z0-9.\/_~%-]+$/) t = "[" t "](" x[7] ")"; print "  - " t; print ""; n = split(x[6], a, "\034"); for (j = 1; j <= n; j++) a[j] = upfirst(a[j]); para(a, 1, n, "    "); print "" }
            }
            other(cv)
            # Other reports
            print ""; print "## Other reports"; print ""
            while ((getline l < filesList) > 0) print "- " md(l)
        }' "$recs" 2>> "$logfile" | cat -s > "$base.md"
    rm -f "$recs" "$recs.files"
}
# --- Support level, updates and reconcile of the release deployed ------------------------------------------------------
# Fields of a SASDeployment (the SAS Deployment Operator copies the support level and the latest releases from SAS):
#   R <cadence name> <version> <release> <support end> <support level>
#   V|C <version> <release> <matches the deployed release>   (latest release of the version, of the cadence)
#   K <type> <status> <reason> <time> <message>   (conditions; a message on several lines continues on untagged lines)
ucCrStatusPath='R{"\t"}{.status.cadenceName}{"\t"}{.status.cadenceVersion}{"\t"}{.status.cadenceRelease}{"\t"}{.status.supportEnd}{"\t"}{.status.supportLevel}{"\n"}V{"\t"}{.status.latest.releaseForVersion.cadenceVersion}{"\t"}{.status.latest.releaseForVersion.cadenceRelease}{"\t"}{.status.latest.releaseForVersion.matchesDeployedRelease}{"\n"}C{"\t"}{.status.latest.releaseForCadence.cadenceVersion}{"\t"}{.status.latest.releaseForCadence.cadenceRelease}{"\t"}{.status.latest.releaseForCadence.matchesDeployedRelease}{"\n"}{range .status.conditions[*]}K{"\t"}{.type}{"\t"}{.status}{"\t"}{.reason}{"\t"}{.lastTransitionTime}{"\t"}{.message}{"\n"}{end}'
# Status of the first SASDeployment of a namespace ($1), as above. Nothing without a SASDeployment, and the line "E" when
# it can't be read (the error goes to the log).
# ucToday (YYYY-MM-DD), when set, replaces the current date in the support checks (tests).
function ucSasDeploymentStatus {
    local names
    # The names first: an empty list isn't an error. The messages are for a cluster without the SASDeployment CRD
    if names=$($KUBECTLCMD -n "$1" get sasdeployment -o name 2>&1); then
        if [[ "$names" != *sasdeployment* ]]; then return; fi
        if $KUBECTLCMD -n "$1" get sasdeployment -o jsonpath="{range .items[0:1]}$ucCrStatusPath{end}" 2>> "$logfile"; then return; fi
    elif [[ "$names" == *"doesn't have a resource type"* || "$names" == *'could not find the requested resource'* ]]; then return
    else echo "WARNING: The SASDeployment of namespace $1 can't be read: $names" >> "$logfile"; fi
    echo E
}
# Support, Updates and Reconcile lines ("<label><TAB><text>", the label is empty on continuation lines).
# $1: release id (S:YYYY.MM, L:YYYY.MM), $2: today (YYYY-MM-DD), $3: Kubernetes minor versions of the cluster
# (e.g. "1.33 1.32"), $4: OpenShift version of the cluster (e.g. "4.21", empty if not OpenShift), stdin: the SASDeployment status (ucSasDeploymentStatus), empty without the operator.
# Without a SASDeployment, the end of Standard Support is estimated: Stable releases are supported until the fourth
# next release (third Thursday of the version month + 4), LTS releases for 24 months from their release (version
# month + 2), on the third Thursday.
# Updates: from the SASDeployment status. New versions also from the release rules (of the same cadence), when the status
# has none. Patches are only in the status.
function ucSupportStatus {
    local k8s ocp known
    known=$(ucRules | LC_ALL=C awk -F '\t' -v c="${1%%:*}:" "$ucAwkRel"'$1 == "rel" && index($2, c) == 1 && vnum(substr($2, 3)) > max { max = vnum(substr($2, 3)); v = substr($2, 3) } END { print v }')
    k8s=$(ucRules | LC_ALL=C awk -F '\t' -v id="$1" '$1 == "k8s" && $2 == id { print $3; exit }')
    ocp=$(ucRules | LC_ALL=C awk -F '\t' -v id="$1" '$1 == "ocp" && $2 == id { print $3; exit }')
    LC_ALL=C awk -F '\t' -v id="$1" -v today="$2" -v minors="$3" -v k8s="$k8s" -v ov="$4" -v ocp="$ocp" -v known="$known" "$ucAwkRel"'
        # Days since 1970-01-01, day of the week (0: Sunday), third Thursday of a month
        function days(y, m, d) { if (m <= 2) { y--; m += 12 } return 365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (m - 3) + 2) / 5) + d - 719469 }
        function thirdThu(y, m,   w) { w = (days(y, m, 1) + 4) % 7; return sprintf("%04d-%02d-%02d", y, m, 1 + (4 - w + 7) % 7 + 14) }
        function plus(v, k,   a, y, m) { split(v, a, "."); y = a[1]; m = a[2] + k; y += int((m - 1) / 12); m = (m - 1) % 12 + 1; return thirdThu(y, m) }
        function dnum(s) { return days(substr(s, 1, 4) + 0, substr(s, 6, 2) + 0, substr(s, 9, 2) + 0) }
        # Release a is newer than b: <date>.<number>
        function newer(a, b,   x, y) { split(a, x, "."); split(b, y, "."); return x[1] + 0 > y[1] + 0 || (x[1] == y[1] && x[2] + 0 > y[2] + 0) }
        $1 == "E" { unread = 1; next }
        $1 == "R" { cr = 1; dr = $4; end = substr($5, 1, 10); level = $6; next }
        $1 == "V" { vv = $2; vr = $3; vm = $4; next }
        $1 == "C" { cv = $2; cr2 = $3; cm = $4; next }
        $1 == "K" { nk++; kt[nk] = $2; ks[nk] = $3; kr[nk] = $4; kd[nk] = $5; km[nk] = $6; for (i = 7; i <= NF; i++) km[nk] = km[nk] " " $i; next }
        nk { km[nk] = km[nk] " " $0 }
        END {
            ver = substr(id, 3)
            # Support
            if (end != "") {
                left = dnum(end) - dnum(today)
                if (left < 0) s = "LIMITED SUPPORT since " end (level == "SUPPORTED" ? " (the SASDeployment still says SUPPORTED)" : " (SASDeployment status)")
                else s = "Standard Support until " end (left <= 30 ? ", in " left " day(s)" : "") " (SASDeployment status" (level != "SUPPORTED" && level != "" ? ": " level : "") ")"
            } else if (id ~ /^[SL]:[0-9][0-9][0-9][0-9]\.[0-9][0-9]$/ && vnum(ver) >= 202209) {
                e = (substr(id, 1, 1) == "S" ? plus(ver, 4) : plus(ver, 26)); left = dnum(e) - dnum(today)
                if (left < -7) s = "LIMITED SUPPORT since about " e " (estimated)"
                else if (left <= 7) s = "Standard Support ends around " e " (estimated)"
                else s = "Standard Support until about " e " (estimated)"
            } else if (id != "") s = "LIMITED SUPPORT (estimated)"
            else s = "not available"
            print "Support\t" s
            # Standard Support also requires a supported Kubernetes version (OpenShift version on OpenShift)
            if (ov != "") {
                if (ocp != "" && !index(" " ocp " ", " " ov " ")) print "\tStandard Support requires a supported OpenShift version: " ocp " (the cluster runs " ov ")"
            } else if (k8s != "" && minors != "") {
                n = split(minors, mv, " "); split(k8s, kv, " "); for (i in kv) ok[kv[i]] = 1; bad = ""
                for (i = 1; i <= n; i++) if (!(mv[i] in ok) && index(" " bad " ", " " mv[i] " ") == 0) bad = bad (bad == "" ? "" : " ") mv[i]
                if (bad != "") print "\tStandard Support requires a supported Kubernetes version: " k8s " (the cluster runs " minors ")"
            }
            # Updates
            if (ver != "") {
                c = substr(id, 1, 2); u = ""; pu = ""
                if (cv != "" && vnum(cv) > vnum(ver)) u = "version update available: " relname(c cv) (cr2 != "" ? " (release " cr2 ")" : "")
                else if (known != "" && vnum(known) > vnum(ver)) u = "version update available: " relname(c known) " (get-k8s-info release rules" (cv != "" ? "; the SASDeployment status doesn\047t have it yet" : "") ")"
                else if (cv == "" && known == ver) u = "latest version known: " relname(c known) " (get-k8s-info release rules)"
                else if (cv == "" && known != "") u = "version updates: not checked, the get-k8s-info release rules go up to " relname(c known)
                if (vr == "") pu = "patch updates: not checked, " (unread ? "the SASDeployment can\047t be read (see the log)" : (cr ? "the SASDeployment status has no update data" : "they are read from the SASDeployment status"))
                else if (vr ~ /^[0-9]+(\.[0-9]+)?$/ && dr ~ /^[0-9]+(\.[0-9]+)?$/ ? newer(vr, dr) : vm == "false") pu = "patch update available: release " vr " of " relname(c (vv != "" ? vv : ver))
                if (u != "" && pu != "") u = u "\n\t" pu; else u = u pu
                print "Updates\t" (u != "" ? u : "up to date (SASDeployment status)")
            }
            # Reconcile: the conditions of the SASDeployment
            for (i = 1; i <= nk; i++) {
                t = kd[i]; sub(/T/, " ", t); sub(/Z$/, " UTC", t)
                line = (kt[i] == "Ready" ? (ks[i] == "True" ? "Ready" : "NOT READY") : kt[i] ": " ks[i]) (kr[i] != "" ? " (" kr[i] ")" : "") (t != "" ? " on " t : "") (km[i] != "" ? ": " km[i] : "")
                print (i == 1 ? "Reconcile" : "") "\t" line
            }
        }'
}
# Docker images of sas-orchestration (with or without a registry in the name), with all their tags
function sasOrchestrationImages {
    local ids
    ids=$(docker image ls 2>> $logfile | awk '$1 ~ /(^|\/)sas-orchestration$/ { print $3 }' | sort -u)
    if [[ -n "$ids" ]]; then docker image ls 2>> $logfile | grep -F "$ids"; fi
}
# Release rules (Kubernetes and Kustomize versions, update paths, sas-bases changes, pod changes, notes) used by the
# assets validation and upgrade checks reports. Generated by rules/build_rules.py from the SAS documentation and the
# sas-bases of each release: don't edit by hand (see rules/README.md).
function ucRules {
    cat <<'GKI_RULES'
rel	L:2022.1	1
rel	S:2022.09	2
rel	L:2022.09	3
rel	S:2022.10	4
rel	S:2022.11	5
rel	S:2022.12	6
rel	S:2023.01	7
rel	S:2023.02	8
rel	S:2023.03	9
rel	L:2023.03	10
rel	S:2023.04	11
rel	S:2023.05	12
rel	S:2023.06	13
rel	S:2023.07	14
rel	S:2023.08	15
rel	S:2023.09	16
rel	S:2023.10	17
rel	L:2023.10	18
rel	S:2023.11	19
rel	S:2023.12	20
rel	S:2024.01	21
rel	S:2024.02	22
rel	S:2024.03	23
rel	L:2024.03	24
rel	S:2024.04	25
rel	S:2024.05	26
rel	S:2024.06	27
rel	S:2024.07	28
rel	S:2024.08	29
rel	S:2024.09	30
rel	L:2024.09	31
rel	S:2024.10	32
rel	S:2024.11	33
rel	S:2024.12	34
rel	S:2025.01	35
rel	S:2025.02	36
rel	S:2025.03	37
rel	L:2025.03	38
rel	S:2025.04	39
rel	S:2025.05	40
rel	S:2025.06	41
rel	S:2025.07	42
rel	S:2025.08	43
rel	S:2025.09	44
rel	L:2025.09	45
rel	S:2025.10	46
rel	S:2025.11	47
rel	S:2025.12	48
rel	S:2026.01	49
rel	S:2026.02	50
rel	S:2026.03	51
rel	L:2026.03	52
rel	S:2026.04	53
rel	S:2026.05	54
rel	S:2026.06	55
rel	S:2026.07	56
rel	S:2026.08	57
rel	S:2026.09	58
rel	L:2026.09	59
rel	S:2026.10	60
rel	S:2026.11	61
rel	S:2026.12	62
k8s	L:2022.09	1.21 1.22 1.23 1.24
k8s	S:2023.03	1.23 1.24 1.25
k8s	L:2023.03	1.23 1.24 1.25
k8s	S:2023.04	1.23 1.24 1.25
k8s	S:2023.05	1.24 1.25 1.26
k8s	S:2023.06	1.24 1.25 1.26
k8s	S:2023.07	1.24 1.25 1.26
k8s	S:2023.08	1.24 1.25 1.26
k8s	S:2023.09	1.25 1.26 1.27
k8s	S:2023.10	1.25 1.26 1.27
k8s	L:2023.10	1.25 1.26 1.27
k8s	S:2023.11	1.25 1.26 1.27
k8s	S:2023.12	1.25 1.26 1.27
k8s	S:2024.01	1.25 1.26 1.27
k8s	S:2024.02	1.26 1.27 1.28
k8s	S:2024.03	1.26 1.27 1.28
k8s	L:2024.03	1.26 1.27 1.28
k8s	S:2024.04	1.26 1.27 1.28
k8s	S:2024.05	1.27 1.28 1.29
k8s	S:2024.06	1.27 1.28 1.29
k8s	S:2024.07	1.27 1.28 1.29
k8s	S:2024.08	1.27 1.28 1.29
k8s	S:2024.09	1.28 1.29 1.30
k8s	L:2024.09	1.28 1.29 1.30
k8s	S:2024.10	1.28 1.29 1.30
k8s	S:2024.11	1.28 1.29 1.30
k8s	S:2024.12	1.28 1.29 1.30
k8s	S:2025.01	1.28 1.29 1.30
k8s	S:2025.02	1.29 1.30 1.31
k8s	S:2025.03	1.29 1.30 1.31
k8s	L:2025.03	1.29 1.30 1.31
k8s	S:2025.04	1.29 1.30 1.31
k8s	S:2025.05	1.30 1.31 1.32
k8s	S:2025.06	1.30 1.31 1.32
k8s	S:2025.07	1.30 1.31 1.32
k8s	S:2025.08	1.30 1.31 1.32
k8s	S:2025.09	1.31 1.32 1.33
k8s	L:2025.09	1.31 1.32 1.33 1.34
k8s	S:2025.10	1.31 1.32 1.33
k8s	S:2025.11	1.31 1.32 1.33
k8s	S:2025.12	1.31 1.32 1.33
k8s	S:2026.01	1.31 1.32 1.33
k8s	S:2026.02	1.32 1.33 1.34
k8s	S:2026.03	1.32 1.33 1.34
k8s	L:2026.03	1.32 1.33 1.34 1.35
k8s	S:2026.04	1.32 1.33 1.34
k8s	S:2026.05	1.33 1.34 1.35
k8s	S:2026.06	1.33 1.34 1.35
k8s	S:2026.07	1.33 1.34 1.35
k8s	S:2026.08	1.33 1.34 1.35
k8s	S:2026.09	1.34 1.35 1.36
k8s	L:2026.09	1.34 1.35 1.36
k8s	S:2026.10	1.34 1.35 1.36
k8s	S:2026.11	1.34 1.35 1.36
k8s	S:2026.12	1.34 1.35 1.36
ocp	L:2022.09	4.8 4.9 4.10 4.11
ocp	S:2022.10	4.9 4.10 4.11
ocp	S:2022.11	4.9 4.10 4.11
ocp	S:2022.12	4.9 4.10 4.11
ocp	S:2023.01	4.9 4.10 4.11
ocp	S:2023.02	4.9 4.10 4.11
ocp	L:2023.03	4.10 4.11 4.12
ocp	S:2023.04	4.10 4.11 4.12
ocp	S:2023.05	4.11 4.12 4.13
ocp	S:2023.06	4.11 4.12 4.13
ocp	S:2023.07	4.11 4.12 4.13
ocp	S:2023.08	4.11 4.12 4.13
ocp	S:2023.09	4.12 4.13
ocp	L:2023.10	4.12 4.13 4.14
ocp	S:2023.11	4.12 4.13 4.14
ocp	S:2023.12	4.12 4.13 4.14
ocp	S:2024.01	4.12 4.13 4.14
ocp	S:2024.02	4.13 4.14
ocp	L:2024.03	4.13 4.14 4.15
ocp	S:2024.04	4.13 4.14 4.15
ocp	S:2024.05	4.14 4.15
ocp	S:2024.06	4.14 4.15
ocp	S:2024.07	4.14 4.15
ocp	S:2024.08	4.14 4.15
ocp	L:2024.09	4.15 4.16
ocp	S:2024.10	4.15 4.16
ocp	S:2024.11	4.15 4.16
ocp	S:2024.12	4.15 4.16 4.17
ocp	S:2025.01	4.15 4.16 4.17
ocp	S:2025.02	4.16 4.17
ocp	L:2025.03	4.16 4.17 4.18
ocp	S:2025.04	4.16 4.17 4.18
ocp	S:2025.05	4.17 4.18
ocp	S:2025.06	4.17 4.18
ocp	S:2025.07	4.17 4.18
ocp	S:2025.08	4.17 4.18 4.19
ocp	L:2025.09	4.18 4.19 4.20
ocp	S:2025.10	4.18 4.19 4.20
ocp	S:2025.11	4.18 4.19 4.20
ocp	S:2025.12	4.18 4.19 4.20
ocp	S:2026.01	4.18 4.19 4.20
ocp	S:2026.02	4.19 4.20
ocp	L:2026.03	4.19 4.20 4.21 4.22
ocp	S:2026.04	4.19 4.20 4.21
ocp	S:2026.05	4.20 4.21 4.22
ocp	S:2026.06	4.20 4.21 4.22
ocp	S:2026.07	4.20 4.21 4.22
ocp	S:2026.08	4.20 4.21 4.22
ocp	L:2026.09	4.21 4.22 5.0
ocp	S:2026.10	4.21 4.22 5.0
ocp	S:2026.11	4.21 4.22 5.0
ocp	S:2026.12	4.21 4.22 5.0
kust	S:2022.09	3.7.0
kust	L:2022.09	3.7.0
kust	S:2022.10	3.7.0
kust	S:2022.11	3.7.0
kust	S:2022.12	3.7.0
kust	S:2023.01	3.7.0
kust	S:2023.02	4.5.7
kust	S:2023.03	5.0.0
kust	L:2023.03	5.0.0
kust	S:2023.04	5.0.0
kust	S:2023.05	5.0.0
kust	S:2023.06	5.0.3
kust	S:2023.07	5.0.3
kust	S:2023.08	5.0.3
kust	S:2023.09	5.0.3
kust	S:2023.10	5.0.3
kust	L:2023.10	5.0.3
kust	S:2023.11	5.0.3
kust	S:2023.12	5.1.1
kust	S:2024.01	5.1.1
kust	S:2024.02	5.1.1
kust	S:2024.03	5.4.3
kust	L:2024.03	5.4.3
kust	S:2024.04	5.1.1
kust	S:2024.05	5.3.0
kust	S:2024.06	5.3.0
kust	S:2024.07	5.3.0
kust	S:2024.08	5.3.0
kust	S:2024.09	5.4.3
kust	L:2024.09	5.4.3
kust	S:2024.10	5.4.3
kust	S:2024.11	5.4.3
kust	S:2024.12	5.4.3
kust	S:2025.01	5.4.3
kust	S:2025.02	5.4.3
kust	S:2025.03	5.4.3
kust	L:2025.03	5.4.3
kust	S:2025.04	5.4.3
kust	S:2025.05	5.4.3
kust	S:2025.06	5.4.3
kust	S:2025.07	5.4.3
kust	S:2025.08	5.4.3
kust	S:2025.09	5.4.3
kust	L:2025.09	5.4.3
kust	S:2025.10	5.4.3
kust	S:2025.11	5.4.3
kust	S:2025.12	5.4.3
kust	S:2026.01	5.4.3
kust	S:2026.02	5.4.3
kust	S:2026.03	5.4.3 5.8.3
kust	L:2026.03	5.4.3 5.8.3
kust	S:2026.04	5.4.3
kust	S:2026.05	5.4.3
kust	S:2026.06	5.4.3
kust	S:2026.07	5.4.3 5.8.3
kust	S:2026.08	5.4.3 5.8.3
kust	S:2026.09	5.8.1 5.8.3
kust	L:2026.09	5.8.1 5.8.3
kust	S:2026.10	5.8.1 5.8.3
kust	S:2026.11	5.8.3
kust	S:2026.12	5.8.3
refgone	L:2022.09	sas-bases/overlays/network/ingress
refgone	L:2022.09	sas-bases/overlays/sas-text-parsing
refgone	L:2022.09	sas-bases/overlays/sas-text-sentiment
refgone	L:2022.09	sas-bases/overlays/sas-text-topics
refgone	L:2023.03	sas-bases/overlays/crunchydata
refgone	L:2023.03	sas-bases/overlays/crunchydata_pgadmin
refgone	L:2023.03	sas-bases/overlays/internal-postgres
refgone	L:2023.03	sas-bases/overlays/internal-postgres/cdspostgres
refgone	L:2023.03	sas-bases/overlays/internal-postgres/crunchydata
refgone	L:2023.03	sas-bases/overlays/internal-postgres/platform-postgres
refgone	L:2023.03	sas-bases/overlays/internal-postgres/postgres-cluster-update
refgone	L:2023.03	sas-bases/overlays/internal-postgres/v1-crd
refgone	L:2023.03	sas-bases/overlays/internal-postgres/v1beta1-crd
refgone	L:2023.03	sas-bases/overlays/internal-postgres/with-crunchydata-v1beta1-crd
refgone	L:2023.10	sas-bases/components/sas-cas-server/sas-cas-backup-agent
refgone	L:2023.10	sas-bases/components/sas-cas-server/sas-cas-consul-agent
refgone	L:2023.10	sas-bases/components/sas-cas-server/sas-cas-server-common
refgone	L:2023.10	sas-bases/components/sas-cas-server/sas-cas-server-shared
refgone	S:2024.11	sas-bases/overlays/multi-tenant/sas-programming-environment
refgone	L:2025.03	sas-bases/overlays/multi-tenant/sas-programming-environment
refgone	S:2025.10	sas-bases/overlays/oracle
refgone	S:2025.12	sas-bases/overlays/oracle/external-oracle
refgone	S:2025.12	sas-bases/overlays/sas-workload-orchestrator
refgone	L:2026.03	sas-bases/overlays/oracle
refgone	L:2026.03	sas-bases/overlays/sas-workload-orchestrator
refgone	S:2026.08	sas-bases/components/crunchydata/internal-platform-airflow
refgone	L:2026.09	sas-bases/components/crunchydata/internal-platform-airflow
refgone	S:2026.12	sas-bases/components/crunchydata/internal-platform-postgres-systemdb
refgone	S:2026.12	sas-bases/overlays/postgres/external-postgres-systemdb
refgone	S:2026.12	sas-bases/overlays/postgres/platform-postgres-systemdb
exgone	L:2022.09	sas-bases/examples/disable-seeding/transformers.yaml	
exgone	L:2022.09	sas-bases/examples/redis/redis-modify-memory.yaml	examples/redis/operator/redis-disable-persistence.yaml examples/redis/operator/redis-modify-cluster-replicas.yaml examples/redis/operator/redis-modify-server-config.yaml (+2 more)	redis
exgone	L:2022.09	sas-bases/examples/sas-connect-spawner/enable-spawned-servers/enable-spawned-servers.yaml	
exgone	L:2022.09	sas-bases/examples/sas-esp-operator/ESPConfig/espconfig-env-variables.yaml	examples/sas-esp-operator/espconfig/espconfig-env-variables.yaml examples/sas-esp-operator/espconfig/espconfig-properties.yaml	ESPConfig
exgone	L:2022.09	sas-bases/examples/sas-esp-operator/ESPConfig/espconfig-properties.yaml	examples/sas-esp-operator/espconfig/espconfig-env-variables.yaml examples/sas-esp-operator/espconfig/espconfig-properties.yaml	ESPConfig
exgone	L:2023.03	sas-bases/examples/configure-postgres/internal/pgo-client/resources.yaml	
exgone	L:2023.03	sas-bases/examples/crunchydata/crunchydata-metrics/disable-collect.yaml	examples/crunchydata/backups/crunchy-pgbackrest-backup-config-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-cds-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-platform-transformer.yaml (+8 more)
exgone	L:2023.03	sas-bases/examples/crunchydata/crunchydata-metrics/disable-pgbadger.yaml	examples/crunchydata/backups/crunchy-pgbackrest-backup-config-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-cds-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-platform-transformer.yaml (+8 more)
exgone	L:2023.03	sas-bases/examples/crunchydata/openshift/pgo-backrest-scc.yaml	examples/crunchydata/backups/crunchy-pgbackrest-backup-config-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-cds-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-platform-transformer.yaml (+8 more)
exgone	L:2023.03	sas-bases/examples/crunchydata/openshift/pgo-scc.yaml	examples/crunchydata/backups/crunchy-pgbackrest-backup-config-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-cds-transformer.yaml examples/crunchydata/pgo4upgrade/crunchy-upgrade-platform-transformer.yaml (+8 more)
exgone	L:2023.03	sas-bases/examples/postgres/configure/cloud-sql-proxy.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env	configure
exgone	L:2023.03	sas-bases/examples/postgres/configure/external-cdspostgres.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/configure/external-postgres.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-cdspatroni-custom-config-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-cdspatroni-custom-config.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-cdspghba-custom-config-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-cdspghba-custom-config.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-cdspostgres-custom-config-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-cdspostgres-custom-config.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-patroni-custom-config-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-patroni-custom-config.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-pghba-custom-config-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-pghba-custom-config.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-postgres-custom-config-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/custom-config/sas-postgres-custom-config.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/pod-resource-limits-settings/postgres-pods-resource-limits-settings-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/replicas/postgres-replicas-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/storage/postgres-storage-transformer.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/postgres/upgrade/pgtask-rmdata.yaml	examples/postgres/cloud-sql-proxy.yaml examples/postgres/dataserver-transformer.yaml examples/postgres/postgres-user.env
exgone	L:2023.03	sas-bases/examples/sas-many-task-computing/casuser/casuser.yaml	
exgone	L:2023.03	sas-bases/examples/sas-many-task-computing/storage.yaml	
exgone	L:2023.03	sas-bases/examples/sas-risk-alm/storage.yaml	
exgone	L:2023.03	sas-bases/examples/sas-risk-etl/oobseeding/oobseeding.yaml	
exgone	L:2023.03	sas-bases/examples/sas-tenant-job/tenant-offboard-job-generate-name-transformer.yaml	examples/sas-tenant-job/resetpw/tenant-resetpw-job-tls-transformer.yaml examples/sas-tenant-job/resetpw/tenant-resetpw-job.yaml
exgone	L:2023.03	sas-bases/examples/sas-tenant-job/tenant-onboard-job-generate-name-transformer.yaml	examples/sas-tenant-job/resetpw/tenant-resetpw-job-tls-transformer.yaml examples/sas-tenant-job/resetpw/tenant-resetpw-job.yaml
exgone	S:2023.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/prepJobtemplate.yaml	examples/sas-decisions-runtime-builder/buildkit/buildkit-client-certs.yaml examples/sas-decisions-runtime-builder/buildkit/buildkit-daemon-certs.yaml examples/sas-decisions-runtime-builder/buildkit/buildkitd.yaml (+4 more)
exgone	S:2023.09	sas-bases/examples/sas-model-repository/python/python-transformer.yaml	examples/sas-model-repository/restore/restore-transformer.yaml
exgone	S:2023.09	sas-bases/examples/sas-risk-cirrus-core/resources/core_transform.yaml	
exgone	S:2023.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/setuserns.yaml	
exgone	L:2023.10	sas-bases/examples/sas-decisions-runtime-builder/kaniko/prepJobtemplate.yaml	examples/sas-decisions-runtime-builder/buildkit/buildkit-client-certs.yaml examples/sas-decisions-runtime-builder/buildkit/buildkit-daemon-certs.yaml examples/sas-decisions-runtime-builder/buildkit/buildkitd.yaml (+6 more)
exgone	L:2023.10	sas-bases/examples/sas-model-repository/python/python-transformer.yaml	examples/sas-model-repository/restore/restore-transformer.yaml
exgone	L:2023.10	sas-bases/examples/sas-risk-cirrus-core/resources/core_transform.yaml	
exgone	S:2023.12	sas-bases/examples/backup/configure/sas-scan-job-modify-resources-transformer.yaml	
exgone	S:2023.12	sas-bases/examples/backup/sas-scan-job-template.yaml	
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/buildkit-client-certs.yaml	
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/buildkit-daemon-certs.yaml	
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/buildkitd.yaml	
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/podtemplate.yaml		buildkit
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/sa.yaml		buildkit
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/setuserns.yaml	
exgone	S:2023.12	sas-bases/examples/sas-model-publish/buildkit/storage.yaml		buildkit
exgone	S:2024.01	sas-bases/examples/data-agent-server-tenant/single-tenant-cronjob-rbac-transformer.yaml	examples/data-agent-server-tenant/multi-tenant-rbac-transformer.yaml examples/data-agent-server-tenant/single-tenant-rbac-transformer.yaml
exgone	S:2024.01	sas-bases/examples/sas-data-agent-server-colocated/single-tenant-colocated-rbac-transformer.yaml	examples/sas-data-agent-server-colocated/multi-tenant-rbac-transformer.yaml examples/sas-data-agent-server-colocated/single-tenant-rbac-transformer.yaml
exgone	S:2024.02	sas-bases/examples/azure/blob/configmaps.yaml	
exgone	S:2024.02	sas-bases/examples/azure/blob/secrets.yaml	
exgone	S:2024.02	sas-bases/examples/azure/blob/transformers.yaml	
exgone	S:2024.03	sas-bases/examples/sas-event-stream-processing-studio-app/pvc/resources-mt.yaml	
exgone	L:2024.03	sas-bases/examples/azure/blob/configmaps.yaml	
exgone	L:2024.03	sas-bases/examples/azure/blob/secrets.yaml	
exgone	L:2024.03	sas-bases/examples/azure/blob/transformers.yaml	
exgone	L:2024.03	sas-bases/examples/backup/configure/sas-scan-job-modify-resources-transformer.yaml	examples/backup/configure/sas-backup-job-modify-fsgroup-transformer.yaml examples/backup/configure/sas-scheduled-backup-all-sources-change-default-schedule.yaml examples/backup/configure/sas-scheduled-backup-incr-job-change-default-schedule.yaml
exgone	L:2024.03	sas-bases/examples/backup/sas-scan-job-template.yaml	examples/backup/configure/sas-backup-job-modify-fsgroup-transformer.yaml examples/backup/configure/sas-scheduled-backup-all-sources-change-default-schedule.yaml examples/backup/configure/sas-scheduled-backup-incr-job-change-default-schedule.yaml
exgone	L:2024.03	sas-bases/examples/data-agent-server-tenant/single-tenant-cronjob-rbac-transformer.yaml	examples/data-agent-server-tenant/multi-tenant-rbac-transformer.yaml examples/data-agent-server-tenant/single-tenant-rbac-transformer.yaml
exgone	L:2024.03	sas-bases/examples/sas-data-agent-server-colocated/single-tenant-colocated-rbac-transformer.yaml	examples/sas-data-agent-server-colocated/multi-tenant-rbac-transformer.yaml examples/sas-data-agent-server-colocated/single-tenant-rbac-transformer.yaml
exgone	L:2024.03	sas-bases/examples/sas-event-stream-processing-studio-app/pvc/resources-mt.yaml	
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/buildkit-client-certs.yaml	
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/buildkit-daemon-certs.yaml	
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/buildkitd.yaml	
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/podtemplate.yaml		buildkit
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/sa.yaml		buildkit
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/setuserns.yaml	
exgone	L:2024.03	sas-bases/examples/sas-model-publish/buildkit/storage.yaml		buildkit
exgone	S:2024.04	sas-bases/examples/data-agent-server-tenant/multi-tenant-rbac-transformer.yaml	
exgone	S:2024.04	sas-bases/examples/data-agent-server-tenant/single-tenant-rbac-transformer.yaml	
exgone	S:2024.07	sas-bases/examples/backup/configure/sas-backup-copy-job-modify-resources-transformer.yaml	examples/backup/configure/sas-backup-pv-copy-cleanup-job-modify-resources-transformer.yaml
exgone	S:2024.07	sas-bases/examples/backup/sas-backup-copy-job.yaml	examples/backup/configure/sas-backup-pv-copy-cleanup-job-modify-resources-transformer.yaml
exgone	S:2024.07	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-disable-patch-transformer.yaml	
exgone	S:2024.07	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-daemonset-disable.yaml	
exgone	S:2024.07	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-daemonset-enable.yaml	
exgone	S:2024.07	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-statefulset-disable.yaml	
exgone	S:2024.07	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-statefulset-enable.yaml	
exgone	S:2024.09	sas-bases/examples/security/container-security/update-fsgroup.yaml	examples/security/container-security/configmap-inputs.yaml
exgone	L:2024.09	sas-bases/examples/backup/configure/sas-backup-copy-job-modify-resources-transformer.yaml	examples/backup/configure/sas-backup-pv-copy-cleanup-job-modify-resources-transformer.yaml
exgone	L:2024.09	sas-bases/examples/backup/sas-backup-copy-job.yaml	examples/backup/configure/sas-backup-pv-copy-cleanup-job-modify-resources-transformer.yaml
exgone	L:2024.09	sas-bases/examples/data-agent-server-tenant/multi-tenant-rbac-transformer.yaml	
exgone	L:2024.09	sas-bases/examples/data-agent-server-tenant/single-tenant-rbac-transformer.yaml	
exgone	L:2024.09	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-disable-patch-transformer.yaml	examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml
exgone	L:2024.09	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-daemonset-disable.yaml	examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml
exgone	L:2024.09	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-daemonset-enable.yaml	examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml
exgone	L:2024.09	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-statefulset-disable.yaml	examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml
exgone	L:2024.09	sas-bases/examples/sas-workload-orchestrator/enable-disable/sas-workload-orchestrator-patch-statefulset-enable.yaml	examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml
exgone	L:2024.09	sas-bases/examples/security/container-security/update-fsgroup.yaml	examples/security/container-security/configmap-inputs.yaml
exgone	S:2024.11	sas-bases/examples/multi-tenant/sas-programming-environment/podtemplates-add-volume-subpath.yaml	
exgone	S:2024.11	sas-bases/examples/multi-tenant/sasdefault.yaml	
exgone	S:2024.11	sas-bases/examples/sas-event-stream-processing-studio-app/pvc/resources.yaml	examples/sas-event-stream-processing-studio-app/storage/esp-storage-size-transformer.yaml
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/kustomization-offboard.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/kustomization-onboard.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/resetpw/tenant-resetpw-job-tls-transformer.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/resetpw/tenant-resetpw-job.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/tenant-job-service-account-role.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/tenant-offboard-job-tls-transformer.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/tenant-offboard-job.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/tenant-onboard-job-tls-transformer.yaml	
exgone	S:2024.11	sas-bases/examples/sas-tenant-job/tenant-onboard-job.yaml	
exgone	S:2024.12	sas-bases/examples/redis/operator/redis-disable-persistence.yaml	
exgone	S:2024.12	sas-bases/examples/redis/operator/redis-modify-cluster-replicas.yaml	
exgone	S:2024.12	sas-bases/examples/redis/operator/redis-modify-server-config.yaml	
exgone	S:2024.12	sas-bases/examples/redis/operator/redis-modify-storage.yaml	
exgone	S:2025.02	sas-bases/examples/sas-risk-cirrus-alm/resources/alm_transform.yaml	examples/sas-risk-cirrus-alm/configuration.env
exgone	S:2025.02	sas-bases/examples/sas-risk-cirrus-mrm/resources/mrm_transform.yaml	examples/sas-risk-cirrus-mrm/configuration.env
exgone	S:2025.02	sas-bases/examples/sas-risk-cirrus-rcc/resources/core_transform.yaml	examples/sas-risk-cirrus-rcc/configuration.env
exgone	S:2025.02	sas-bases/examples/sas-risk-cirrus-rfm/resources/rfm_transform.yaml	examples/sas-risk-cirrus-rfm/configuration.env
exgone	S:2025.02	sas-bases/examples/sas-risk-cirrus-rm/resources/rm_transform.yaml	examples/sas-risk-cirrus-rm/configuration.env
exgone	S:2025.03	sas-bases/examples/crunchydata/pgo4upgrade/crunchy-upgrade-cds-transformer.yaml	
exgone	S:2025.03	sas-bases/examples/crunchydata/pgo4upgrade/crunchy-upgrade-platform-transformer.yaml	
exgone	S:2025.03	sas-bases/examples/crunchydata/pgo4upgrade/pgtask-rmdata.yaml	
exgone	S:2025.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/publish-sa.yaml	examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml
exgone	S:2025.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/publish-storage.yaml	examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml
exgone	S:2025.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/updateJobtemplate.yaml	examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml	buildkit
exgone	L:2025.03	sas-bases/examples/crunchydata/pgo4upgrade/crunchy-upgrade-cds-transformer.yaml	
exgone	L:2025.03	sas-bases/examples/crunchydata/pgo4upgrade/crunchy-upgrade-platform-transformer.yaml	
exgone	L:2025.03	sas-bases/examples/crunchydata/pgo4upgrade/pgtask-rmdata.yaml	
exgone	L:2025.03	sas-bases/examples/multi-tenant/sas-programming-environment/podtemplates-add-volume-subpath.yaml	
exgone	L:2025.03	sas-bases/examples/multi-tenant/sasdefault.yaml	
exgone	L:2025.03	sas-bases/examples/redis/operator/redis-disable-persistence.yaml	
exgone	L:2025.03	sas-bases/examples/redis/operator/redis-modify-cluster-replicas.yaml	
exgone	L:2025.03	sas-bases/examples/redis/operator/redis-modify-server-config.yaml	
exgone	L:2025.03	sas-bases/examples/redis/operator/redis-modify-storage.yaml	
exgone	L:2025.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/publish-sa.yaml	examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml
exgone	L:2025.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/publish-storage.yaml	examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml
exgone	L:2025.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/updateJobtemplate.yaml	examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml	buildkit
exgone	L:2025.03	sas-bases/examples/sas-event-stream-processing-studio-app/pvc/resources.yaml	examples/sas-event-stream-processing-studio-app/storage/esp-storage-size-transformer.yaml
exgone	L:2025.03	sas-bases/examples/sas-risk-cirrus-alm/resources/alm_transform.yaml	examples/sas-risk-cirrus-alm/configuration.env
exgone	L:2025.03	sas-bases/examples/sas-risk-cirrus-mrm/resources/mrm_transform.yaml	examples/sas-risk-cirrus-mrm/configuration.env
exgone	L:2025.03	sas-bases/examples/sas-risk-cirrus-rcc/resources/core_transform.yaml	examples/sas-risk-cirrus-rcc/configuration.env
exgone	L:2025.03	sas-bases/examples/sas-risk-cirrus-rfm/resources/rfm_transform.yaml	examples/sas-risk-cirrus-rfm/configuration.env
exgone	L:2025.03	sas-bases/examples/sas-risk-cirrus-rm/resources/rm_transform.yaml	examples/sas-risk-cirrus-rm/configuration.env
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/kustomization-offboard.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/kustomization-onboard.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/resetpw/tenant-resetpw-job-tls-transformer.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/resetpw/tenant-resetpw-job.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/tenant-job-service-account-role.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/tenant-offboard-job-tls-transformer.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/tenant-offboard-job.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/tenant-onboard-job-tls-transformer.yaml	
exgone	L:2025.03	sas-bases/examples/sas-tenant-job/tenant-onboard-job.yaml	
exgone	S:2025.06	sas-bases/examples/backup/sas-adhoc-backup-job-template.yaml	
exgone	S:2025.06	sas-bases/examples/backup/sas-scheduled-backup-job-template.yaml	
exgone	S:2025.08	sas-bases/examples/data-quality/storageclass/storage-class-transformer.yaml	examples/data-quality/storagesize/configuration.env
exgone	S:2025.08	sas-bases/examples/kerberos/http/configmaps.yaml	examples/kerberos/http/configuration.env	http
exgone	S:2025.08	sas-bases/examples/kerberos/http/secrets.yaml	examples/kerberos/http/configuration.env	http
exgone	S:2025.09	sas-bases/examples/sas-cirrus-watchlist-screening/resources/generators.yaml	
exgone	S:2025.09	sas-bases/examples/sas-data-agent-server-colocated/multi-tenant-rbac-transformer.yaml	
exgone	S:2025.09	sas-bases/examples/sas-data-agent-server-colocated/single-tenant-rbac-transformer.yaml	
exgone	S:2025.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/sa.yaml		kaniko
exgone	S:2025.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/storage.yaml		kaniko
exgone	S:2025.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/updateJobtemplate.yaml	
exgone	S:2025.09	sas-bases/examples/sas-model-publish/git/storage.yaml	examples/sas-model-publish/git/configuration.env
exgone	S:2025.09	sas-bases/examples/sas-model-publish/kaniko/podtemplate.yaml	examples/sas-model-publish/git/configuration.env
exgone	S:2025.09	sas-bases/examples/sas-model-publish/kaniko/sa.yaml	examples/sas-model-publish/git/configuration.env
exgone	S:2025.09	sas-bases/examples/sas-model-publish/kaniko/storage.yaml	examples/sas-model-publish/git/configuration.env
exgone	L:2025.09	sas-bases/examples/backup/sas-adhoc-backup-job-template.yaml	
exgone	L:2025.09	sas-bases/examples/backup/sas-scheduled-backup-job-template.yaml	
exgone	L:2025.09	sas-bases/examples/data-quality/storageclass/storage-class-transformer.yaml	examples/data-quality/storagesize/configuration.env
exgone	L:2025.09	sas-bases/examples/kerberos/http/configmaps.yaml	examples/kerberos/http/configuration.env	http
exgone	L:2025.09	sas-bases/examples/kerberos/http/secrets.yaml	examples/kerberos/http/configuration.env	http
exgone	L:2025.09	sas-bases/examples/sas-data-agent-server-colocated/multi-tenant-rbac-transformer.yaml	
exgone	L:2025.09	sas-bases/examples/sas-data-agent-server-colocated/single-tenant-rbac-transformer.yaml	
exgone	L:2025.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/sa.yaml		kaniko
exgone	L:2025.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/storage.yaml		kaniko
exgone	L:2025.09	sas-bases/examples/sas-decisions-runtime-builder/kaniko/updateJobtemplate.yaml	
exgone	L:2025.09	sas-bases/examples/sas-model-publish/git/storage.yaml	examples/sas-model-publish/git/configuration.env
exgone	L:2025.09	sas-bases/examples/sas-model-publish/kaniko/podtemplate.yaml	examples/sas-model-publish/git/configuration.env
exgone	L:2025.09	sas-bases/examples/sas-model-publish/kaniko/sa.yaml	examples/sas-model-publish/git/configuration.env
exgone	L:2025.09	sas-bases/examples/sas-model-publish/kaniko/storage.yaml	examples/sas-model-publish/git/configuration.env
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/buildkit-client-certs.yaml	
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/buildkit-daemon-certs.yaml	
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/buildkitd.yaml	
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/publish-job-template.yaml	
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/sa.yaml	
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/storage.yaml	
exgone	S:2025.10	sas-bases/examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml	
exgone	S:2025.10	sas-bases/examples/sas-risk-cirrus-krm/resources/krm_transform.yaml	examples/sas-risk-cirrus-krm/resources/configuration.env
exgone	S:2025.12	sas-bases/examples/configure-elasticsearch/internal/topology/single-node-topology.yaml	examples/configure-elasticsearch/internal/topology/update-heapsize-single-nodeset.yaml
exgone	S:2025.12	sas-bases/examples/sas-detection/container-configuration-secure.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/container-configuration.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/detection-engine-deployment.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/ingress-setup-insecure.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/ingress-setup-passthrough-tls.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/ingress-setup-secure.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/openshift-route-passthrough-mtls.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/openshift-route.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-detection/roles-and-rolebinding.yaml	examples/sas-detection/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-daemonset-resources.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-host-user-defined-resources-script-storage.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	S:2025.12	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-statefulset-resources.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-backup-job-modify-resources-transformer.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-backup-pv-copy-cleanup-job-modify-resources-transformer.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-common-backup-data-storage-class-transformer.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-common-backup-data-storage-size-transformer.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-scheduled-backup-all-sources-change-default-schedule.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-scheduled-backup-incr-job-change-default-schedule.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/backup/configure/sas-scheduled-backup-job-change-default-backup-transformer.yaml	examples/backup/sas-backup-config.env
exgone	S:2026.02	sas-bases/examples/migration/configure/sas-migration-job-modify-resources-transformer.yaml	
exgone	S:2026.02	sas-bases/examples/restore/configure/sas-restore-job-modify-resources-transformer.yaml	examples/restore/sas-restore-config.env
exgone	S:2026.02	sas-bases/examples/sas-rfc-solution-workloads/install/tls-certificates.yaml	examples/sas-rfc-solution-workloads/install/envoy.yaml examples/sas-rfc-solution-workloads/install/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/fullstack-mtls-cert-manager-config.yaml
exgone	S:2026.02	sas-bases/examples/sas-watch-config/sample/visualinvestigator/alert-gen-bdsl.yaml	examples/sas-watch-config/sample/base/rws-contour.yaml
exgone	S:2026.02	sas-bases/examples/sas-watch-config/sample/visualinvestigator/sas-watchlist-screening-admin-patch.yaml	examples/sas-watch-config/sample/base/rws-contour.yaml
exgone	S:2026.02	sas-bases/examples/sas-watch-config/sample/visualinvestigator/sas-watchlist-screening-async-patch.yaml	examples/sas-watch-config/sample/base/rws-contour.yaml
exgone	S:2026.02	sas-bases/examples/sas-watch-config/sample/visualinvestigator/sas-watchlist-screening-rt-patch.yaml	examples/sas-watch-config/sample/base/rws-contour.yaml
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/deployment.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/envoy.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/frontdoor-mtls-cert-manager-config.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/fullstack-mtls-cert-manager-config.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/image-pull-secrets.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/messaging-secret-patch.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/namespace.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/rbac.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/runtime-secrets.properties	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/runtime.properties	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	S:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/settings.properties	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/main/deployment.yaml (+8 more)	install
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-backup-job-modify-resources-transformer.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-backup-pv-copy-cleanup-job-modify-resources-transformer.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-common-backup-data-storage-class-transformer.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-common-backup-data-storage-size-transformer.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-scheduled-backup-all-sources-change-default-schedule.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-scheduled-backup-incr-job-change-default-schedule.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/backup/configure/sas-scheduled-backup-job-change-default-backup-transformer.yaml	examples/backup/sas-backup-config.env
exgone	L:2026.03	sas-bases/examples/configure-elasticsearch/internal/topology/single-node-topology.yaml	examples/configure-elasticsearch/internal/topology/update-heapsize-single-nodeset.yaml
exgone	L:2026.03	sas-bases/examples/migration/configure/sas-migration-job-modify-resources-transformer.yaml	
exgone	L:2026.03	sas-bases/examples/restore/configure/sas-restore-job-modify-resources-transformer.yaml	examples/restore/sas-restore-config.env
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/buildkit-client-certs.yaml	
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/buildkit-daemon-certs.yaml	
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/buildkitd.yaml	
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/publish-job-template.yaml	
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/sa.yaml	
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/storage.yaml	
exgone	L:2026.03	sas-bases/examples/sas-decisions-runtime-builder/buildkit/update-job-template.yaml	
exgone	L:2026.03	sas-bases/examples/sas-detection/container-configuration-secure.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/container-configuration.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/detection-engine-deployment.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/ingress-setup-insecure.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/ingress-setup-passthrough-tls.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/ingress-setup-secure.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/openshift-route-passthrough-mtls.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/openshift-route.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-detection/roles-and-rolebinding.yaml	examples/sas-detection/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/deployment.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/image-pull-secrets.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/messaging-secret-patch.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/namespace.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/rbac.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/runtime-secrets.properties	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/runtime.properties	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-rfc-solution-workloads/install/settings.properties	examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/frontdoor-mtls-fullstack-tls-cert-manager-config.yaml examples/sas-rfc-solution-workloads/install/cert-manager/fullstack-mtls-cert-manager-config.yaml (+9 more)	install
exgone	L:2026.03	sas-bases/examples/sas-risk-cirrus-krm/resources/krm_transform.yaml	examples/sas-risk-cirrus-krm/resources/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-daemonset-resources.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-host-user-defined-resources-script-storage.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-initial-configuration-change.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-prometheus-pushgateway-url.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	L:2026.03	sas-bases/examples/sas-workload-orchestrator/configure/sas-workload-orchestrator-statefulset-resources.yaml	examples/sas-workload-orchestrator-server/configure/configuration.env examples/sas-workload-orchestrator-server/configure/sas-workload-orchestrator-server-host-user-defined-resources-script-storage.yaml examples/sas-workload-orchestrator/configure/configuration.env
exgone	S:2026.06	sas-bases/examples/gateway-configuration/httproute-target-gateway-listener-input-configmap-generator.yaml	examples/gateway-configuration/httproute-configuration-inputs.yaml examples/gateway-configuration/listenerset.yaml
exgone	S:2026.06	sas-bases/examples/sas-rfc-solution-workloads/install/main/namespace.yaml	
exgone	S:2026.07	sas-bases/examples/sas-watch-config/sample/base/database/db.changelog-postgres.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rep-postgres.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-procs.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-vi-entities.yaml (+10 more)
exgone	S:2026.07	sas-bases/examples/sas-watch-config/sample/base/database/db.changelog-vi-payments-postgres.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rep-postgres.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-procs.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-vi-entities.yaml (+10 more)
exgone	S:2026.07	sas-bases/examples/sas-watch-config/sample/base/database/db.changelog-vi-postgres.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rep-postgres.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-procs.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-vi-entities.yaml (+10 more)
exgone	S:2026.09	sas-bases/examples/sas-watch-config/sample/base/database/db.changelog-rep-postgres.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rws-va-reports.yaml
exgone	S:2026.09	sas-bases/examples/sas-watch-config/sample/rws-security/rws-add-custom-ca-base.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rws-va-reports.yaml
exgone	L:2026.09	sas-bases/examples/cas/configure/cas-enable-backing-store.yaml	examples/cas/configure/cas-configure-backing-store.yaml
exgone	L:2026.09	sas-bases/examples/cas/configure/cas-enable-default-backing-store.yaml	examples/cas/configure/cas-configure-backing-store.yaml
exgone	L:2026.09	sas-bases/examples/sas-rfc-solution-workloads/install/main/namespace.yaml	examples/sas-rfc-solution-workloads/install/cert-manager/passthrough-mtls-cert-manager-config.yaml
exgone	L:2026.09	sas-bases/examples/sas-watch-config/sample/base/database/db.changelog-postgres.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rws-procs.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-va-reports.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-vi-entities.yaml (+12 more)
exgone	L:2026.09	sas-bases/examples/sas-watch-config/sample/base/database/db.changelog-vi-postgres.yaml	examples/sas-watch-config/sample/base/database/db.changelog-rws-procs.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-va-reports.yaml examples/sas-watch-config/sample/base/database/db.changelog-rws-vi-entities.yaml (+12 more)
exgone	S:2026.11	sas-bases/examples/cas/configure/cas-enable-backing-store.yaml	examples/cas/configure/cas-configure-backing-store.yaml
exgone	S:2026.11	sas-bases/examples/cas/configure/cas-enable-default-backing-store.yaml	examples/cas/configure/cas-configure-backing-store.yaml
exgone	S:2026.12	sas-bases/examples/sas-event-stream-processing-studio-app/storage/esp-storage-size-transformer.yaml	
exgone	S:2026.12	sas-bases/examples/sas-migration-manager/scale-migration-on.yaml	
exgone	S:2026.12	sas-bases/examples/sas-risk-cirrus-ecl/configuration.env	
exgone	S:2026.12	sas-bases/examples/sas-risk-cirrus-ecl/sas-risk-cirrus-ecl-secret.env	
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/bdsl/bdsl.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/rws-admin-route.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)	base
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/rws-contour.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)	base
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/rws-image-pull-secrets.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/rws-ingress.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)	base
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/rws-rt-route.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)	base
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/base/rws-settings.yaml	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)
exgone	S:2026.12	sas-bases/examples/sas-watch-config/sample/settings.properties	examples/sas-watch-config/sample/base/bdsl/admin.yaml examples/sas-watch-config/sample/base/bdsl/alert.yaml examples/sas-watch-config/sample/base/bdsl/async.yaml (+15 more)
pycfg	default.cflags	1	-fPIC
pycfg	default.configure_opts	1	--enable-optimizations
pycfg	default.pip_install_nobinary	1	Prophet sas_kernel
pycfg	default.pip_install_packages	1	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy rpy2 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy
pycfg	default.python_signature	1	https://www.python.org/ftp/python/3.8.11/Python-3.8.11.tgz.asc
pycfg	default.python_signer	1	https://keybase.io/ambv/pgp_keys.asc
pycfg	default.python_tarball	1	https://www.python.org/ftp/python/3.8.11/Python-3.8.11.tgz
pycfg	default_py.cflags	3,10,12-46,48-62	-fPIC
pycfg	default_py.configure_opts	3,10,12-46,48-62	--enable-optimizations
pycfg	default_py.pip_extra_url	33-46,48-62	none
pycfg	default_py.pip_index_url	33-46,48-62	none
pycfg	default_py.pip_install_nobinary	3	Prophet sas_kernel
pycfg	default_py.pip_install_opts	10,12-28,30	--force-reinstall
pycfg	default_py.pip_install_opts	29,31-46,48-62	--upgrade
pycfg	default_py.pip_install_packages	43-46,48-49	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow great-expectations numpy==1.26.4
pycfg	default_py.pip_install_packages	50	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow great-expectations numpy==1.26.4 pandas==2.3.3
pycfg	default_py.pip_install_packages	51-55	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow great-expectations pandas==2.3.3 numpy==1.26.4
pycfg	default_py.pip_install_packages	56-62	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow great-expectations pandas==2.3.3 numpy==2.4.6
pycfg	default_py.pip_install_packages	15-26	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib==0.7.0 sas-ipc-queue great-expectations==0.16.8
pycfg	default_py.pip_install_packages	3	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy rpy2 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim
pycfg	default_py.pip_install_packages	10,12	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy rpy2 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib sas-ipc-queue great-expectations==0.15.49
pycfg	default_py.pip_install_packages	13	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy rpy2 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib sas-ipc-queue great-expectations==0.16.8
pycfg	default_py.pip_install_packages	14	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy rpy2==3.5.12 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib sas-ipc-queue great-expectations==0.16.8
pycfg	default_py.pip_install_packages	37-42	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy==1.10 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow great-expectations
pycfg	default_py.pip_install_packages	29-36	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy==1.10 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib==0.7.0 sas-ipc-queue great-expectations pydantic
pycfg	default_py.pip_install_packages	27	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy==1.10 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib==0.7.0 sas-ipc-queue great-expectations==0.16.8
pycfg	default_py.pip_install_packages	28	Prophet sas_kernel matplotlib sasoptpy sas-esppy NeuralProphet scipy==1.10 Flask XGBoost TensorFlow pybase64 scikit-learn statsmodels sympy mlxtend Skl2onnx nbeats-pytorch ESRNN onnxruntime opencv-python zipfile38 json2 pyenchant nltk spacy gensim pyarrow hnswlib==0.7.0 sas-ipc-queue great-expectations==0.16.8 pydantic
pycfg	default_py.pip_local_packages	36-46,48-49	false
pycfg	default_py.pip_local_packages	50-62	true
pycfg	default_py.pip_r_packages	17-46,48-62	rpy2
pycfg	default_py.pip_r_packages	15-16	rpy2==3.5.12
pycfg	default_py.pip_r_profile	16-46,48-62	default_r
pycfg	default_py.python_signature	27-31	https://www.python.org/ftp/python/3.10.14/Python-3.10.14.tgz.asc
pycfg	default_py.python_signature	32-46	https://www.python.org/ftp/python/3.11.10/Python-3.11.10.tgz.asc
pycfg	default_py.python_signature	48-61	https://www.python.org/ftp/python/3.12.12/Python-3.12.12.tgz.asc
pycfg	default_py.python_signature	62	https://www.python.org/ftp/python/3.12.15/Python-3.12.15.tgz.asc
pycfg	default_py.python_signature	3	https://www.python.org/ftp/python/3.8.13/Python-3.8.13.tgz.asc
pycfg	default_py.python_signature	10	https://www.python.org/ftp/python/3.8.15/Python-3.8.15.tgz.asc
pycfg	default_py.python_signature	12	https://www.python.org/ftp/python/3.8.16/Python-3.8.16.tgz.asc
pycfg	default_py.python_signature	13-26	https://www.python.org/ftp/python/3.9.16/Python-3.9.16.tgz.asc
pycfg	default_py.python_signer	48-62	https://github.com/Yhg1s.gpg
pycfg	default_py.python_signer	3,10,12-26	https://keybase.io/ambv/pgp_keys.asc
pycfg	default_py.python_signer	27-46	https://keybase.io/pablogsal/pgp_keys.asc
pycfg	default_py.python_tarball	27-31	https://www.python.org/ftp/python/3.10.14/Python-3.10.14.tgz
pycfg	default_py.python_tarball	32-46	https://www.python.org/ftp/python/3.11.10/Python-3.11.10.tgz
pycfg	default_py.python_tarball	48-61	https://www.python.org/ftp/python/3.12.12/Python-3.12.12.tgz
pycfg	default_py.python_tarball	62	https://www.python.org/ftp/python/3.12.15/Python-3.12.15.tgz
pycfg	default_py.python_tarball	3	https://www.python.org/ftp/python/3.8.13/Python-3.8.13.tgz
pycfg	default_py.python_tarball	10	https://www.python.org/ftp/python/3.8.15/Python-3.8.15.tgz
pycfg	default_py.python_tarball	12	https://www.python.org/ftp/python/3.8.16/Python-3.8.16.tgz
pycfg	default_py.python_tarball	13-26	https://www.python.org/ftp/python/3.9.16/Python-3.9.16.tgz
pycfg	default_r.cflags	3,10,12-46,48-62	-fPIC
pycfg	default_r.configure_opts	3	--enable-memory-profiling --enable-R-shlib --with-blas --with-lapack --with-readline=no --with-x=no
pycfg	default_r.configure_opts	10,12-46	--enable-memory-profiling --enable-R-shlib --with-blas --with-lapack --with-readline=no --with-x=no --enable-BLAS-shlib
pycfg	default_r.configure_opts	48-62	--enable-memory-profiling --enable-R-shlib --with-lapack=-llapack64 --with-blas=-lblas64 --with-readline=no --with-x=no --enable-BLAS-shlib
pycfg	default_r.local_packages	57-62	false
pycfg	default_r.local_packages	56	true
pycfg	default_r.packages	50-53	R6 dplyr jsonlite httr tidyverse randomForest xgboost forecast arrow logger knitr haven svglite plotly
pycfg	default_r.packages	54-62	R6 dplyr jsonlite httr tidyverse randomForest xgboost forecast arrow logger knitr haven svglite plotly gt
pycfg	default_r.packages	3,10,12-35	dplyr jsonlite httr tidyverse randomForest xgboost forecast
pycfg	default_r.packages	36-46,48-49	dplyr jsonlite httr tidyverse randomForest xgboost forecast arrow logger
pycfg	default_r.pkg_repos	20-46,48-62	https://cran.rstudio.com/ http://cran.rstudio.com/ https://cloud.r-project.org/ http://cloud.r-project.org/
pycfg	default_r.r_tarball	3,10	https://cloud.r-project.org/src/base/R-4/R-4.2.2.tar.gz
pycfg	default_r.r_tarball	12-26	https://cloud.r-project.org/src/base/R-4/R-4.2.3.tar.gz
pycfg	default_r.r_tarball	27-46	https://cloud.r-project.org/src/base/R-4/R-4.3.3.tar.gz
pycfg	default_r.r_tarball	48-62	https://cloud.r-project.org/src/base/R-4/R-4.4.3.tar.gz
pycfg	global.dry_run	20-46,48-62	false
pycfg	global.enabled	1,3,10,12-46,48-62	false
pycfg	global.http_proxy	30-46,48-62	none
pycfg	global.https_proxy	30-46,48-62	none
pycfg	global.profiles	1	default
pycfg	global.pvc	1,3,10,12-46,48-62	/opt/sas/viya/home/sas-pyconfig
pycfg	global.python_enabled	3,10,12-46,48-62	false
pycfg	global.python_profiles	3,10,12-46,48-62	default_py
pycfg	global.r_enabled	3,10,12-46,48-62	false
pycfg	global.r_profiles	3,10,12-46,48-62	default_r
page	1	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0s9qgv8glmg7en15p0518fp1odp.htm
note	L:2022.09	B	CAS Configuration Change	1	
note	L:2022.09	B	Changes for cert-manager in kustomization.yaml	1	
note	L:2022.09	B	Changes to Cross-Origin Resource Sharing Configuration	1	
note	L:2022.09	B	Configuration File Changes	1	SAS Event Stream Processing
note	L:2022.09	B	Configure Internal Instances of PostgreSQL	1	
note	L:2022.09	B	Connect Workload Class Changes	1	
note	L:2022.09	B	Default Certificate Generator Change	1	
note	L:2022.09	B	Delete espserver before the Update	1	SAS Event Stream Processing
note	L:2022.09	B	Directory Name Change	1	SAS Event Stream Processing
note	L:2022.09	B	Kubernetes Server-Side Apply	1	
note	L:2022.09	B	Reduce Required Memory for SAS Conversation Designer	1	SAS Visual Analytics
note	L:2022.09	B	Removal: $deploy/sas-bases/overlays/network/ingress Directory	1	
note	L:2022.09	B	Remove Redis Objects	1	
note	L:2022.09	B	Replace YAML File for SAS Configurator for Open Source	1	
note	L:2022.09	B	SAS Configurator for Open Source Upgrade	1	
note	L:2022.09	B	Same-Site Transformer Change	1	
note	L:2022.09	B	Scale Down Consul Before Update	1	
note	L:2022.09	B	Update the SAS Viya Platform Deployment Operator	1	
note	L:2022.09	B	Updates to cachelocator and cacheserver Services	1	
note	L:2022.09	A	Required PostgreSQL Configuration	1	
note	L:2022.09	A	Update CAS Servers	1	
note	L:2022.09	A	Verify pgBackRest Backup Schedule	1	
page	2	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p037pcslhq3t24n16zv2awogpz5r.htm
note	S:2022.09	B	CAS Configuration Change	2	
note	S:2022.09	B	Delete espserver before the Update	2	SAS Event Stream Processing
note	S:2022.09	B	Remove Redis Objects	2	
note	S:2022.09	B	Updates to cachelocator and cacheserver Services	2	
note	S:2022.09	A	Update CAS Servers	2	
page	3	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1bpcvd3sr8au8n1w9ypcvu31taj.htm
note	S:2022.10	B	CAS Configuration Change	3	
note	S:2022.10	B	CAS and seccomp Mode Changes	3	
note	S:2022.10	B	Changes in GID and UID Management for Identities Microservice	3	
note	S:2022.10	B	Configuration File Changes	3	SAS Event Stream Processing
note	S:2022.10	B	Delete espserver before the Update	3	SAS Event Stream Processing
note	S:2022.10	B	General Update Considerations	3	
note	S:2022.10	B	Remove Redis Objects	3	
note	S:2022.10	B	SAS Configurator for Open Source Upgrade	3	
note	S:2022.10	B	Support for Updates to Red Hat OpenShift Deployments with Crunchy Data 4	3	
note	S:2022.10	B	Update the mirror.yaml File	3	
note	S:2022.10	B	Update to Crunchy Data 5 for External Instances of PostgreSQL	3	
note	S:2022.10	B	Update to Crunchy Data 5 for Internal Instances of PostgreSQL	3	
note	S:2022.10	B	Updates to cachelocator and cacheserver Services	3	
note	S:2022.10	A	Finish Upgrading Crunchy Data	3	
note	S:2022.10	A	Update CAS Servers	3	
page	4	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1xhoh4k7qcxgen15hzb3qnah5lc.htm
note	S:2022.11	B	Add CDS PostgreSQL to SAS Dynamic Actuarial Modeling	4	SAS Dynamic Actuarial Modeling
note	S:2022.11	B	Add CDS PostgreSQL to SAS Model Risk Management	4	SAS Model Risk Management
note	S:2022.11	B	Delete espserver before the Update	4	SAS Event Stream Processing
note	S:2022.11	B	Required PersistentVolumeClaim with RWX Permissions	4	SAS Event Stream Processing
note	S:2022.11	B	SAS Configurator for Open Source Configuration Change	4	
note	S:2022.11	A	Remove cachelocator and cacheserver PVCs	4	
note	S:2022.11	A	Update CAS Servers	4	
page	5	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1cwl9kpqjx1pdn1mj400s74dn3w.htm
note	S:2022.12	B	Delete espserver before the Update	5	SAS Event Stream Processing
note	S:2022.12	B	Required PersistentVolumeClaim with RWX Permissions	5	SAS Event Stream Processing
note	S:2022.12	B	Update Warning	5	SAS Inventory Optimization
note	S:2022.12	A	Remove cachelocator and cacheserver PVCs	5	
note	S:2022.12	A	Update CAS Servers	5	
page	6	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1rinfbfb1ptmtn14vv0cyfsdgzh.htm
note	S:2023.01	B	Add CDS PostgreSQL to SAS Risk Engine	6	SAS Risk Engine
note	S:2023.01	B	Delete espserver before the Update	6	SAS Event Stream Processing
note	S:2023.01	B	Delete sas-risk-samples Job	6	SAS Risk Engine
note	S:2023.01	B	Required PersistentVolumeClaim with RWX Permissions	6	SAS Event Stream Processing
note	S:2023.01	A	Remove cachelocator and cacheserver PVCs	6	
note	S:2023.01	A	Update CAS Servers	6	
page	7	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0wdkggww6pvi5n1lqk0gvonz0au.htm
note	S:2023.02	B	Delete espserver before the Update	7	SAS Event Stream Processing
note	S:2023.02	B	Modified change-viya-volume-storage-class.yaml File	7	
note	S:2023.02	A	Update CAS Servers	7	
page	8	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p08yj05sip48brn1l0wmqv434vs3.htm
note	L:2023.03	B	Add CDS PostgreSQL to SAS Dynamic Actuarial Modeling	8	SAS Dynamic Actuarial Modeling
note	L:2023.03	B	Add CDS PostgreSQL to SAS Model Risk Management	8	SAS Model Risk Management
note	L:2023.03	B	Add CDS PostgreSQL to SAS Risk Engine	8	SAS Risk Engine
note	L:2023.03	B	CAS and seccomp Mode Changes	8	
note	L:2023.03	B	Changes in GID and UID Management for Identities Microservice	8	
note	L:2023.03	B	Configuration File Changes	8	SAS Event Stream Processing
note	L:2023.03	B	Delete espserver before the Update	8	SAS Event Stream Processing
note	L:2023.03	B	Delete sas-risk-samples Job	8	SAS Risk Engine
note	L:2023.03	B	Modified change-viya-volume-storage-class.yaml File	8	
note	L:2023.03	B	Required PersistentVolumeClaim with RWX Permissions	8	SAS Event Stream Processing
note	L:2023.03	B	SAS Configurator for Open Source Configuration Change	8	
note	L:2023.03	B	SAS Viya Platform Deployment Operator Requires an Update	8	
note	L:2023.03	B	Update Transformer File	8	SAS Model Risk Management
note	L:2023.03	B	Update Warning	8	SAS Inventory Optimization
note	L:2023.03	B	Update the mirror.yaml File	8	
note	L:2023.03	B	Update to Crunchy Data 5 for External Instances of PostgreSQL	8	
note	L:2023.03	B	Update to Crunchy Data 5 for Internal Instances of PostgreSQL	8	
note	L:2023.03	B	Updates to cachelocator and cacheserver Services	8	
note	L:2023.03	A	Finish Upgrading Crunchy Data	8	
note	L:2023.03	A	Remove cachelocator and cacheserver PVCs	8	
note	L:2023.03	A	Update CAS Servers	8	
page	9	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0elvstbf8arzan1oxlc5ohjjgpv.htm
note	S:2023.03	B	Delete espserver before the Update	9	SAS Event Stream Processing
note	S:2023.03	B	Modified change-viya-volume-storage-class.yaml File	9	
note	S:2023.03	B	Revised SAS Configurator for Open Source Transformer	9	
note	S:2023.03	B	SAS Viya Platform Deployment Operator Requires an Update	9	
note	S:2023.03	B	Update Transformer File	9	SAS Model Risk Management
note	S:2023.03	A	Update CAS Servers	9	
page	10	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1i17wwecdrgoan1r6audxmyfvnz.htm
note	S:2023.04	B	Avoid Updating to Version 2023.04	10	SAS Business Orchestration Services
note	S:2023.04	B	Delete espserver before the Update	10	SAS Event Stream Processing
note	S:2023.04	B	Modified change-viya-volume-storage-class.yaml File	10	
note	S:2023.04	B	Revised SAS Configurator for Open Source Transformer	10	
note	S:2023.04	B	Update Transformer File	10	SAS Dynamic Actuarial Modeling
note	S:2023.04	A	Update CAS Servers	10	
page	11	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0mwnssb0tgj28n1bszxqu8bj9bs.htm
note	S:2023.05	B	Delete espserver before the Update	11	SAS Event Stream Processing
note	S:2023.05	B	Revised SAS Configurator for Open Source Transformer	11	
note	S:2023.05	A	Update CAS Servers	11	
page	12	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0prqw22699a5fn1pp4480481kxu.htm
note	S:2023.06	B	Delete espserver before the Update	12	SAS Event Stream Processing
note	S:2023.06	B	Revised SAS Configurator for Open Source Transformer	12	
note	S:2023.06	B	Update Transformer File	12	SAS Risk Modeling
note	S:2023.06	A	Update CAS Servers	12	
page	13	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p17zd82o4ub0mfn1vfvcs3rf8yhe.htm
note	S:2023.07	B	Delete espserver before the Update	13	SAS Event Stream Processing
note	S:2023.07	B	Revised SAS Configurator for Open Source Transformer	13	
note	S:2023.07	B	SAS Risk Modeling Requires a Git Repository	13	SAS Risk Modeling
note	S:2023.07	A	Update CAS Servers	13	
page	14	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n13cw11gt5f349n1t3bjbj12srgy.htm
note	S:2023.08	B	Delete espserver before the Update	14	SAS Event Stream Processing
note	S:2023.08	B	Revised SAS Configurator for Open Source Transformer	14	
note	S:2023.08	B	SAS Risk Modeling Requires a Git Repository	14	SAS Risk Modeling
note	S:2023.08	B	SAS Workload Orchestrator Included in Deployment by Default	14	
note	S:2023.08	A	Update CAS Servers	14	
page	15	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0hv4ql31kgcpkn1cgpnlndzw13c.htm
note	S:2023.09	B	Configuration for Workflow Service Tasks	15	SAS Risk Modeling
note	S:2023.09	B	Configure qpStartupOptions for SAS Environment Manager	15	SAS Intelligent Planning
note	S:2023.09	B	Delete espserver before the Update	15	SAS Event Stream Processing
note	S:2023.09	B	SAS Risk Modeling Requires a Git Repository	15	SAS Risk Modeling
note	S:2023.09	A	Crunchy Data seccompProfile Patch	15	
note	S:2023.09	A	Update CAS Servers	15	
page	16	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n158v89z3iwd0sn1jrnigy1wy0h5.htm
note	L:2023.10	B	Configuration for Workflow Service Tasks	16	SAS Risk Modeling
note	L:2023.10	B	Configure qpStartupOptions for SAS Environment Manager	16	SAS Intelligent Planning
note	L:2023.10	B	Delete espserver before the Update	16	SAS Event Stream Processing
note	L:2023.10	B	Modified change-viya-volume-storage-class.yaml File	16	
note	L:2023.10	B	New File Required for OpenShift Container Registry	16	
note	L:2023.10	B	Remove Transformer from kustomization yaml File	16	SAS Conversation Designer
note	L:2023.10	B	Revised SAS Configurator for Open Source Transformer	16	
note	L:2023.10	B	SAS Risk Modeling Requires a Git Repository	16	SAS Risk Modeling
note	L:2023.10	B	SAS Workload Orchestrator Included in Deployment by Default	16	
note	L:2023.10	B	Update Transformer File	16	SAS Dynamic Actuarial Modeling
note	L:2023.10	B	Update Transformer File	16	SAS Risk Modeling
note	L:2023.10	B	Updated Security Resource File	16	
note	L:2023.10	A	Crunchy Data seccompProfile Patch	16	
note	L:2023.10	A	Delete Crunchy Data Operator Upgrade Deployment	16	
note	L:2023.10	A	Update CAS Servers	16	
page	17	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0y0ksklvfe6adn1lttmxzuuf9v4.htm
note	S:2023.10	B	Configuration for Workflow Service Tasks	17	SAS Risk Modeling
note	S:2023.10	B	Configure qpStartupOptions for SAS Environment Manager	17	SAS Intelligent Planning
note	S:2023.10	B	Delete espserver before the Update	17	SAS Event Stream Processing
note	S:2023.10	B	New File Required for OpenShift Container Registry	17	
note	S:2023.10	B	Remove Transformer from kustomization yaml File	17	SAS Conversation Designer
note	S:2023.10	B	SAS Risk Modeling Requires a Git Repository	17	SAS Risk Modeling
note	S:2023.10	B	SAS Workload Orchestrator Included in Deployment by Default	17	
note	S:2023.10	B	Updated Security Resource File	17	
note	S:2023.10	A	Crunchy Data seccompProfile Patch	17	
note	S:2023.10	A	Delete Crunchy Data Operator Upgrade Deployment	17	
note	S:2023.10	A	Update CAS Servers	17	
page	18	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0p3iqigrhaxxsn1b53t2el1644o.htm
note	S:2023.11	B	Configure qpStartupOptions for SAS Environment Manager	18	SAS Intelligent Planning
note	S:2023.11	B	Delete espserver before the Update	18	SAS Event Stream Processing
note	S:2023.11	B	Remove Transformer from kustomization yaml File	18	SAS Conversation Designer
note	S:2023.11	A	Crunchy Data seccompProfile Patch	18	
note	S:2023.11	A	Delete Crunchy Data Operator Upgrade Deployment	18	
note	S:2023.11	A	Update CAS Servers	18	
page	19	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1az3zxkt6d9k7n1lj6tfqxxn030.htm
note	S:2023.12	B	Change to SingleStore Cluster Definition	19	SAS Viya with SingleStore
note	S:2023.12	B	Delete espserver before the Update	19	SAS Event Stream Processing
note	S:2023.12	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	19	
note	S:2023.12	A	Crunchy Data seccompProfile Patch	19	
note	S:2023.12	A	Update CAS Servers	19	
page	20	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0tzqlzh3q4g0mn0zbt0i1pi1ppy.htm
note	S:2024.01	B	Delete espserver before the Update	20	SAS Event Stream Processing
note	S:2024.01	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	20	
note	S:2024.01	A	Crunchy Data seccompProfile Patch	20	
note	S:2024.01	A	Update CAS Servers	20	
page	21	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0beupq5frcg75n10aqnw45fx1ix.htm
note	S:2024.02	B	Changes to Client Requirements	21	SAS/ACCESS Interface to MongoDB
note	S:2024.02	B	Changes to Client Requirements	21	SAS/ACCESS Interface to MySQL
note	S:2024.02	B	Delete espserver before the Update	21	SAS Event Stream Processing
note	S:2024.02	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	21	
note	S:2024.02	B	Scale Down Pods Before Update	21	Analytics Resources
note	S:2024.02	A	Crunchy Data seccompProfile Patch	21	
note	S:2024.02	A	Remove Row-Level Bypass Privileges	21	SAS Anti-Money Laundering
note	S:2024.02	A	Scale Up Pods After Update	21	Analytics Resources
note	S:2024.02	A	Update CAS Servers	21	
page	22	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0keb80ccpbf0nn1chekeju7qyxu.htm
note	L:2024.03	B	Change to SingleStore Cluster Definition	22	SAS Viya with SingleStore
note	L:2024.03	B	Changes to Client Requirements	22	SAS/ACCESS Interface to MongoDB
note	L:2024.03	B	Changes to Client Requirements	22	SAS/ACCESS Interface to MySQL
note	L:2024.03	B	Configure qpStartupOptions for SAS Environment Manager	22	SAS Intelligent Planning
note	L:2024.03	B	Delete espserver before the Update	22	SAS Event Stream Processing
note	L:2024.03	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	22	
note	L:2024.03	B	OpenSearch Adds Configurable Parameters for Retaining Audit Log Indices	22	OpenSearch
note	L:2024.03	B	Remove Transformer from kustomization yaml File	22	SAS Conversation Designer
note	L:2024.03	B	Required Ingress Controller Configuration	22	
note	L:2024.03	B	Required Transformer for SAS Event Stream Manager	22	SAS Event Stream Processing
note	L:2024.03	B	Required Transformer for SAS Event Stream Processing Studio	22	SAS Event Stream Processing
note	L:2024.03	B	Save espserver Resources	22	SAS Event Stream Processing
note	L:2024.03	B	Scale Down Pods Before Update	22	Analytics Resources
note	L:2024.03	B	Support for Apache Airflow	22	SAS Allowance for Credit Loss
note	L:2024.03	B	Support for Apache Airflow	22	SAS Climate Risk Stress Testing
note	L:2024.03	B	Support for Apache Airflow	22	SAS Credit Risk Stress Testing
note	L:2024.03	B	Support for Apache Airflow	22	SAS Expected Credit Loss
note	L:2024.03	B	Support for Apache Airflow	22	SAS Insurance Capital Management
note	L:2024.03	B	Support for Apache Airflow	22	SAS Insurance Contract Valuation Foundation
note	L:2024.03	B	Support for Apache Airflow	22	SAS Regulatory Capital Management
note	L:2024.03	B	Support for Apache Airflow	22	SAS Stress Testing
note	L:2024.03	A	Crunchy Data seccompProfile Patch	22	
note	L:2024.03	A	Delete Crunchy Data Operator Upgrade Deployment	22	
note	L:2024.03	A	Remove Row-Level Bypass Privileges	22	SAS Anti-Money Laundering
note	L:2024.03	A	Restore Projects After Update	22	SAS Event Stream Processing
note	L:2024.03	A	Scale Up Pods After Update	22	Analytics Resources
note	L:2024.03	A	Update CAS Servers	22	
page	23	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n12fokgbk6zrm5n1bxll2qjuj9io.htm
note	S:2024.03	B	Delete espserver before the Update	23	SAS Event Stream Processing
note	S:2024.03	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	23	
note	S:2024.03	B	OpenSearch Adds Configurable Parameters for Retaining Audit Log Indices	23	OpenSearch
note	S:2024.03	B	Required Transformer for SAS Event Stream Manager	23	SAS Event Stream Processing
note	S:2024.03	B	Required Transformer for SAS Event Stream Processing Studio	23	SAS Event Stream Processing
note	S:2024.03	B	Save espserver Resources	23	SAS Event Stream Processing
note	S:2024.03	B	Support for Apache Airflow	23	SAS Allowance for Credit Loss
note	S:2024.03	B	Support for Apache Airflow	23	SAS Climate Risk Stress Testing
note	S:2024.03	B	Support for Apache Airflow	23	SAS Credit Risk Stress Testing
note	S:2024.03	B	Support for Apache Airflow	23	SAS Expected Credit Loss
note	S:2024.03	B	Support for Apache Airflow	23	SAS Insurance Capital Management
note	S:2024.03	B	Support for Apache Airflow	23	SAS Insurance Contract Valuation Foundation
note	S:2024.03	B	Support for Apache Airflow	23	SAS Regulatory Capital Management
note	S:2024.03	B	Support for Apache Airflow	23	SAS Stress Testing
note	S:2024.03	A	Crunchy Data seccompProfile Patch	23	
note	S:2024.03	A	Restore Projects After Update	23	SAS Event Stream Processing
note	S:2024.03	A	Update CAS Servers	23	
page	24	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p1ueztugy8qn4mn1l4xs4ct48h1v.htm
note	S:2024.04	C	Pods Removed	24	
page	25	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0gu4cr4rn94icn17hhd99vkceo7.htm
note	S:2024.04	B	Delete espserver before the Update	25	SAS Event Stream Processing
note	S:2024.04	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	25	
note	S:2024.04	B	SAS Configurator for Open Source Requires SCC for OpenShift	25	
note	S:2024.04	B	Save espserver Resources	25	SAS Event Stream Processing
note	S:2024.04	A	Crunchy Data seccompProfile Patch	25	
note	S:2024.04	A	Restore Projects After Update	25	SAS Event Stream Processing
note	S:2024.04	A	Update CAS Servers	25	
page	26	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n086hql7a2vek7n1p22vg601lvbp.htm
note	S:2024.05	C	Kubernetes Requirements	26	
note	S:2024.05	C	Kustomize Requirement	26	
note	S:2024.05	C	Pod Changes	26	
page	27	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0130a8a5dvxcwn1sjdq8bq0vwel.htm
note	S:2024.05	B	Delete espserver before the Update	27	SAS Event Stream Processing
note	S:2024.05	B	Revised acl_transform.yaml File	27	SAS Allowance for Credit Loss
note	S:2024.05	B	Revised alm_transform.yaml File	27	SAS Asset and Liability Management
note	S:2024.05	B	Revised core_transform.yaml File	27	SAS Risk Cirrus Core
note	S:2024.05	B	Revised ecl_transform.yaml File	27	SAS Expected Credit Loss
note	S:2024.05	B	Revised icm_transform.yaml File	27	SAS Insurance Capital Management
note	S:2024.05	B	Revised mrm_transform.yaml File	27	SAS Model Risk Management
note	S:2024.05	B	Revised pcpricing_transform.yaml File	27	SAS Dynamic Actuarial Modeling
note	S:2024.05	B	Revised rfm_transform.yaml File	27	SAS Risk Factor Manager
note	S:2024.05	B	Revised rm_transform.yaml File	27	SAS Risk Modeling
note	S:2024.05	B	Revised st_transform.yaml File	27	SAS Stress Testing
note	S:2024.05	B	Save espserver Resources	27	SAS Event Stream Processing
note	S:2024.05	A	Crunchy Data seccompProfile Patch	27	
note	S:2024.05	A	New Functionality for SAS Anti-Money Laundering	27	SAS Anti-Money Laundering
note	S:2024.05	A	Restore Projects After Update	27	SAS Event Stream Processing
note	S:2024.05	A	Update CAS Servers	27	
page	28	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1tqn5kcxujkubn19eqfx2sgbjn9.htm
note	S:2024.06	C	Pod Changes	28	
page	29	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1ufex4k7ynd1vn1outicael6jh4.htm
note	S:2024.06	B	Delete espserver before the Update	29	SAS Event Stream Processing
note	S:2024.06	B	Revised rcm_transform.yaml File	29	SAS Regulatory Capital Management
note	S:2024.06	B	Save espserver Resources	29	SAS Event Stream Processing
note	S:2024.06	A	Restore Projects After Update	29	SAS Event Stream Processing
note	S:2024.06	A	Update CAS Servers	29	
page	30	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1dj5kwjgy18l4n1wz877r9t9rru.htm
note	S:2024.07	C	Pod Changes	30	
page	31	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1dehuz8qch9m1n1627r0jbnmc8l.htm
note	S:2024.07	B	Delete espserver before the Update	31	SAS Event Stream Processing
note	S:2024.07	B	OpenSearch Adds Configurable Parameters for Retaining Audit Log Indices	31	OpenSearch
note	S:2024.07	B	Revised kafka_configuration_patch.yaml File	31	SAS RFC Solution Configuration
note	S:2024.07	B	SAS Workload Orchestrator Configuration File Location Change	31	
note	S:2024.07	B	Save espserver Resources	31	SAS Event Stream Processing
note	S:2024.07	A	Restore Projects after Update	31	SAS Event Stream Processing
note	S:2024.07	A	Update CAS Servers	31	
page	32	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1wmt29ijnc8nyn18b8ri48ucafb.htm
note	S:2024.08	C	Ingress Controller Required Configuration	32	
note	S:2024.08	C	Pod Changes	32	
page	33	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p08v0nmsixrozhn1lz6q9op4wzzg.htm
note	S:2024.08	B	Delete espserver Before the Update	33	SAS Event Stream Processing
note	S:2024.08	B	Required Ingress Controller Configuration	33	
note	S:2024.08	B	Save espserver Resources	33	SAS Event Stream Processing
note	S:2024.08	A	Restore Projects After Update	33	SAS Event Stream Processing
note	S:2024.08	A	Update CAS Servers	33	
page	34	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1s87rn4lff99wn16hodkkloq4zl.htm
note	L:2024.09	C	Ingress Controller	34	
note	L:2024.09	C	Pods Removed or Merged Into Other Pods	34	
page	35	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1dsbvuxydozedn1uq9m1inbhbyk.htm
note	L:2024.09	B	Delete espserver Before the Update	35	SAS Event Stream Processing
note	L:2024.09	B	File Used to Identify fsGroup Has Changed	35	
note	L:2024.09	B	Job Definition Rule Change Affects Group-Managed Service Account Functionality	35	
note	L:2024.09	B	OpenSearch Adds Configurable Parameters for Retaining Audit Log Indices	35	OpenSearch
note	L:2024.09	B	Required Ingress Controller Configuration	35	
note	L:2024.09	B	Revised acl_transform.yaml File	35	SAS Allowance for Credit Loss
note	L:2024.09	B	Revised alm_transform.yaml File	35	SAS Asset and Liability Management
note	L:2024.09	B	Revised core_transform.yaml File	35	SAS Risk Cirrus Core
note	L:2024.09	B	Revised ecl_transform.yaml File	35	SAS Expected Credit Loss
note	L:2024.09	B	Revised icm_transform.yaml File	35	SAS Insurance Capital Management
note	L:2024.09	B	Revised kafka_configuration_patch.yaml File	35	SAS RFC Solution Configuration
note	L:2024.09	B	Revised mrm_transform.yaml File	35	SAS Model Risk Management
note	L:2024.09	B	Revised pcpricing_transform.yaml File	35	SAS Dynamic Actuarial Modeling
note	L:2024.09	B	Revised rcm_transform.yaml File	35	SAS Regulatory Capital Management
note	L:2024.09	B	Revised rfm_transform.yaml File	35	SAS Risk Factor Manager
note	L:2024.09	B	Revised rm_transform.yaml File	35	SAS Risk Modeling
note	L:2024.09	B	Revised st_transform.yaml File	35	SAS Stress Testing
note	L:2024.09	B	SAS Configurator for Open Source Requires SCC for OpenShift	35	
note	L:2024.09	B	SAS Workload Orchestrator Configuration File Location Change	35	
note	L:2024.09	B	Save espserver Resources	35	SAS Event Stream Processing
note	L:2024.09	B	Upgrade to PostgreSQL 16	35	
note	L:2024.09	A	Guest Access	35	
note	L:2024.09	A	New Functionality for SAS Anti-Money Laundering	35	SAS Anti-Money Laundering
note	L:2024.09	A	PostgreSQL 16 Post-Upgrade Processing	35	
note	L:2024.09	A	Restore Projects After Update	35	SAS Event Stream Processing
note	L:2024.09	A	Update CAS Servers	35	
page	36	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1xr86jbo95ypon1uqxec2appo90.htm
note	S:2024.09	C	Changes to Kubernetes Requirements	36	
note	S:2024.09	C	Kustomize Requirement	36	
note	S:2024.09	C	Pod Changes	36	
page	37	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1991473o0i7krn1o4r3mw7116f7.htm
note	S:2024.09	B	Delete espserver Before the Update	37	SAS Event Stream Processing
note	S:2024.09	B	File Used to Identify fsGroup Has Changed	37	
note	S:2024.09	B	Required Ingress Controller Configuration	37	
note	S:2024.09	B	Save espserver Resources	37	SAS Event Stream Processing
note	S:2024.09	B	Upgrade to PostgreSQL 16	37	
note	S:2024.09	A	Guest Access	37	
note	S:2024.09	A	PostgreSQL 16 Post-Upgrade Processing	37	
note	S:2024.09	A	Restore Projects After Update	37	SAS Event Stream Processing
note	S:2024.09	A	Update CAS Servers	37	
page	38	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1tzlvad54t1ljn1o64338oytbbz.htm
note	S:2024.10	C	Ingress Controller Required Configuration	38	
note	S:2024.10	C	Kustomize Requirement	38	
note	S:2024.10	C	Pod Changes	38	
note	S:2024.10	C	SAS Configurator for Open Source Support for Python 3.11	38	
page	39	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n03w0go05stc1pn17a5jf0vwcxcn.htm
note	S:2024.10	B	Delete espserver Before the Update	39	SAS Event Stream Processing
note	S:2024.10	B	Required Ingress Controller Configuration	39	
note	S:2024.10	B	Revised SAS Configurator for Open Source Transformer	39	
note	S:2024.10	B	Save espserver Resources	39	SAS Event Stream Processing
note	S:2024.10	B	Updated Configuration File	39	SAS Risk Cirrus Core
note	S:2024.10	A	Guest Access	39	
note	S:2024.10	A	Restore Projects After Update	39	SAS Event Stream Processing
note	S:2024.10	A	Update CAS Servers	39	
page	40	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0bd4xfi2zdeksn0zccdcngxb80r.htm
note	S:2024.11	C	Ingress Controller Required Configuration	40	
note	S:2024.11	C	Pod Changes	40	
page	41	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0sz0l51fukxgcn10riky5so5r4i.htm
note	S:2024.11	B	Change to CAS Backing Store Enablement	41	
note	S:2024.11	B	Delete espserver Before the Update	41	SAS Event Stream Processing
note	S:2024.11	B	Ensure RabbitMQ Feature Flags Are Enabled	41	
note	S:2024.11	B	PVC Changes	41	SAS Event Stream Processing
note	S:2024.11	B	Required Ingress Controller Configuration	41	
note	S:2024.11	B	Save espserver Resources	41	SAS Event Stream Processing
note	S:2024.11	A	Guest Access	41	
note	S:2024.11	A	Restore Projects After Update	41	SAS Event Stream Processing
note	S:2024.11	A	Update CAS Servers	41	
page	42	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n01z2krhqbfxz3n1d5mu16afu08k.htm
note	S:2024.12	C	Ingress Controller Required Configuration	42	
note	S:2024.12	C	OpenShift Support	42	
note	S:2024.12	C	Pod Changes	42	
note	S:2024.12	C	Time-to-Live Value for Kubernetes Jobs	42	
page	43	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0rpmay1wld9lxn1pwhviaawibzl.htm
note	S:2024.12	B	Delete espserver Before the Update	43	SAS Event Stream Processing
note	S:2024.12	B	Red Hat OpenShift and Root Routes	43	
note	S:2024.12	B	Required Ingress Controller Configuration	43	
note	S:2024.12	B	Save espserver Resources	43	SAS Event Stream Processing
note	S:2024.12	A	Guest Access	43	
note	S:2024.12	A	Restore Projects After Update	43	SAS Event Stream Processing
note	S:2024.12	A	Update CAS Servers	43	
page	44	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p1mvr8eknmb6dln1uh1ls6mol705.htm
note	S:2025.01	C	Update Procedure for SAS with SingleStore	44	
page	45	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p09zvhida2twzzn1hfilg9ampehu.htm
note	S:2025.01	B	Delete espserver Before the Update	45	SAS Event Stream Processing
note	S:2025.01	B	Save espserver Resources	45	SAS Event Stream Processing
note	S:2025.01	B	Updated Storage Class Transformer	45	
note	S:2025.01	A	Restore Projects After Update	45	SAS Event Stream Processing
note	S:2025.01	A	Update CAS Servers	45	
page	46	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0whnek473peyqn1x6qjeiqh232z.htm
note	S:2025.02	C	Calico CNI Support	46	
note	S:2025.02	C	Changes to Kubernetes Requirements	46	
note	S:2025.02	C	Ingress Requirements	46	
note	S:2025.02	C	Pod Changes	46	
page	47	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0vdkl2t8lz8con12r0osyib1tv0.htm
note	S:2025.02	B	Delete espserver Before the Update	47	SAS Event Stream Processing
note	S:2025.02	B	Enable Risk Cirrus Objects Features	47	SAS Risk Offerings
note	S:2025.02	B	SAS Allowance for Credit Loss Configuration Changes	47	SAS Allowance for Credit Loss
note	S:2025.02	B	SAS Asset and Liability Management Configuration Changes	47	SAS Asset and Liability Management
note	S:2025.02	B	SAS Dynamic Actuarial Modeling Configuration Changes	47	SAS Dynamic Actuarial Modeling
note	S:2025.02	B	SAS Expected Credit Loss Configuration Changes	47	SAS Expected Credit Loss
note	S:2025.02	B	SAS Insurance Capital Management Configuration Changes	47	SAS Insurance Capital Management
note	S:2025.02	B	SAS Insurance Contract Valuation Foundation Configuration Changes	47	SAS Insurance Contract Valuation Foundation
note	S:2025.02	B	SAS Integrated Regulatory Reporting Configuration Changes	47	SAS Integrated Regulatory Reporting
note	S:2025.02	B	SAS Model Risk Management Configuration Changes	47	SAS Model Risk Management
note	S:2025.02	B	SAS Regulatory Capital Management Configuration Changes	47	SAS Regulatory Capital Management
note	S:2025.02	B	SAS Risk Cirrus Core Configuration Changes	47	SAS Risk Cirrus Core
note	S:2025.02	B	SAS Risk Factor Manager Configuration Changes	47	SAS Risk Factor Manager
note	S:2025.02	B	SAS Risk Modeling Configuration Changes	47	SAS Risk Modeling
note	S:2025.02	B	SAS Stress Testing Configuration Changes	47	SAS Stress Testing
note	S:2025.02	B	Save espserver Resources	47	SAS Event Stream Processing
note	S:2025.02	B	Updated Storage Class Transformer	47	
note	S:2025.02	A	Configure the Multi-Language Python Library for the Enhanced SAS Compute Server	47	
note	S:2025.02	A	Multiple Configuration Definitions for SAML Identity Providers	47	
note	S:2025.02	A	Restore Projects After Update	47	SAS Event Stream Processing
note	S:2025.02	A	Update CAS Servers	47	
page	48	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p15mdx7we3dm4on1eu5yi0r630b2.htm
note	L:2025.03	C	Ingress Controller	48	
note	L:2025.03	C	Pod Changes	48	
note	L:2025.03	C	Time-to-Live Value for Kubernetes Jobs	48	
note	L:2025.03	C	Update Procedure for SAS SpeedyStore	48	
page	49	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0n5wok7sqj0g3n1csdpy0ryph43.htm
note	L:2025.03	B	Change to CAS Backing Store Enablement	49	
note	L:2025.03	B	Delete espserver Before the Update	49	SAS Event Stream Processing
note	L:2025.03	B	Enable Risk Cirrus Objects Features	49	SAS Risk Offerings
note	L:2025.03	B	Ensure RabbitMQ Feature Flags Are Enabled	49	
note	L:2025.03	B	Impala ODBC Driver Client Change	49	SAS/ACCESS to Impala
note	L:2025.03	B	PVC Changes	49	SAS Event Stream Processing
note	L:2025.03	B	Red Hat OpenShift and Root Routes	49	
note	L:2025.03	B	Required Ingress Controller Configuration	49	
note	L:2025.03	B	Revised Overlay Requires Revision to Base kustomization.yaml File	49	SAS Model Repository Service
note	L:2025.03	B	Revised SAS Configurator for Open Source Transformer	49	
note	L:2025.03	B	SAS Allowance for Credit Loss Configuration Changes	49	SAS Allowance for Credit Loss
note	L:2025.03	B	SAS Asset and Liability Management Configuration Changes	49	SAS Asset and Liability Management
note	L:2025.03	B	SAS Dynamic Actuarial Modeling Configuration Changes	49	SAS Dynamic Actuarial Modeling
note	L:2025.03	B	SAS Expected Credit Loss Configuration Changes	49	SAS Expected Credit Loss
note	L:2025.03	B	SAS Insurance Capital Management Configuration Changes	49	SAS Insurance Capital Management
note	L:2025.03	B	SAS Insurance Contract Valuation Foundation Configuration Changes	49	SAS Insurance Contract Valuation Foundation
note	L:2025.03	B	SAS Integrated Regulatory Reporting Configuration Changes	49	SAS Integrated Regulatory Reporting
note	L:2025.03	B	SAS Model Risk Management Configuration Changes	49	SAS Model Risk Management
note	L:2025.03	B	SAS Regulatory Capital Management Configuration Changes	49	SAS Regulatory Capital Management
note	L:2025.03	B	SAS Risk Cirrus Core Configuration Changes	49	SAS Risk Cirrus Core
note	L:2025.03	B	SAS Risk Factor Manager Configuration Changes	49	SAS Risk Factor Manager
note	L:2025.03	B	SAS Risk Modeling Configuration Changes	49	SAS Risk Modeling
note	L:2025.03	B	SAS Stress Testing Configuration Changes	49	SAS Stress Testing
note	L:2025.03	B	Save espserver Resources	49	SAS Event Stream Processing
note	L:2025.03	B	Update Configuration for SAS Servers Using Kerberos on OpenShift	49	
note	L:2025.03	B	Updated Configuration File	49	SAS Risk Cirrus Core
note	L:2025.03	B	Updated Storage Class Transformer	49	
note	L:2025.03	A	Configure the Multi-Language Python Library for the Enhanced SAS Compute Server	49	
note	L:2025.03	A	Guest Access	49	
note	L:2025.03	A	Multiple Configuration Definitions for SAML Identity Providers	49	
note	L:2025.03	A	Multiple OIDC Configurations with Same Issuer Property	49	
note	L:2025.03	A	Restore Projects After Update	49	SAS Event Stream Processing
note	L:2025.03	A	Revise JREOPTION for Updated JDBC Data Connector	49	SAS/ACCESS to Spark
note	L:2025.03	A	Update CAS Servers	49	
page	50	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n09xbra4uccw52n1vftp3v6agdc9.htm
note	S:2025.03	C	Ingress Requirements	50	
note	S:2025.03	C	SAS with SingleStore	50	
page	51	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0air5hmeo3o7pn1duatauyh28hy.htm
note	S:2025.03	B	Delete espserver Before the Update	51	SAS Event Stream Processing
note	S:2025.03	B	Impala ODBC Driver Client Change	51	SAS/ACCESS to Impala
note	S:2025.03	B	Revised SAS Configurator for Open Source Transformer	51	
note	S:2025.03	B	Save espserver Resources	51	SAS Event Stream Processing
note	S:2025.03	B	Update Configuration for SAS Servers Using Kerberos on OpenShift	51	
note	S:2025.03	B	Updated Storage Class Transformer	51	
note	S:2025.03	A	Multiple Configuration Definitions for SAML Identity Providers	51	
note	S:2025.03	A	Multiple OIDC Configurations with Same Issuer Property	51	
note	S:2025.03	A	Restore Projects After Update	51	SAS Event Stream Processing
note	S:2025.03	A	Revise JREOPTION for Updated JDBC Data Connector	51	SAS/ACCESS to Spark
note	S:2025.03	A	Update CAS Servers	51	
page	52	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1bjfnarh8hp8bn1g1lkq6lo7qxf.htm
note	S:2025.04	C	Ingress Requirements	52	
page	53	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1dw6ujahhf5aen1112afbtaya20.htm
note	S:2025.04	B	Changes for Launcher Service Transformers	53	
note	S:2025.04	B	Revised Configuration YAML File	53	SAS Detection Architecture
note	S:2025.04	B	Update Configuration for SAS Servers Using Kerberos on OpenShift	53	
note	S:2025.04	B	Updated Storage Class Transformer	53	
note	S:2025.04	A	Guest Access	53	
note	S:2025.04	A	Multiple Configuration Definitions for SAML Identity Providers	53	
note	S:2025.04	A	Multiple OIDC Configurations with Same Issuer Property	53	
note	S:2025.04	A	Update CAS Servers	53	
page	54	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0u8mx20qt4mtdn10k2pxhsfwtnc.htm
note	S:2025.05	C	Calico CNI Support	54	
note	S:2025.05	C	Ingress Requirements	54	
note	S:2025.05	C	Kubernetes Requirements	54	
page	55	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p170l834s6dfp6n16n63y24ep0da.htm
note	S:2025.05	B	Updated Storage Class Transformer	55	
note	S:2025.05	A	Multiple OIDC Configurations with Same Issuer Property	55	
note	S:2025.05	A	Update CAS Servers	55	
page	56	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1isjfbcvlxxkpn147btgon9vyse.htm
note	S:2025.06	C	Ingress Requirements	56	
note	S:2025.06	C	Pod Changes	56	
page	57	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0wrtd6gxizjjvn12iulns7d8ktb.htm
note	S:2025.06	B	BuildKit Replaces Kaniko as Default for Container Images	57	SAS Decisions Runtime Builder
note	S:2025.06	B	Revised ASTORES Transformer File	57	SAS Micro Analytic Service
note	S:2025.06	B	Revised Time-Sensitive Configuration Files	57	SAS Decisions Runtime Builder
note	S:2025.06	B	Updated CAS Host Launch Configuration Files	57	
note	S:2025.06	B	Updated Storage Class Transformer	57	
note	S:2025.06	A	Continue to Use Kaniko for Container Images	57	SAS Decisions Runtime Builder
note	S:2025.06	A	Multiple OIDC Configurations with Same Issuer Property	57	
note	S:2025.06	A	Restart the Daemon Buildkit Pod	57	SAS Decisions Runtime Builder
note	S:2025.06	A	Update CAS Servers	57	
page	58	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p0dciolgciffy0n1vbseevaildz2.htm
note	S:2025.07	C	Ingress Requirements	58	
note	S:2025.07	C	Pod Changes	58	
page	59	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p17fx0z22l5j2hn1c5yx2r9fsyo9.htm
note	S:2025.07	B	BuildKit Replaces Kaniko as Default for Container Images	59	SAS Decisions Runtime Builder
note	S:2025.07	B	Revised ASTORES Transformer File	59	SAS Micro Analytic Service
note	S:2025.07	B	Revised Configuration File	59	SAS Decisions Runtime Builder
note	S:2025.07	B	Revised Time-Sensitive Configuration Files	59	SAS Decisions Runtime Builder
note	S:2025.07	A	Continue to Use Kaniko for Container Images	59	SAS Decisions Runtime Builder
note	S:2025.07	A	Restart the Daemon Buildkit Pod	59	SAS Decisions Runtime Builder
note	S:2025.07	A	Update CAS Servers	59	
page	60	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0rvrheig7af1hn1hfexkg3z791h.htm
note	S:2025.08	C	Ingress Requirements	60	
note	S:2025.08	C	Pod Changes	60	
page	61	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p0cwchnxgq87jhn18iu3uaqzltl8.htm
note	S:2025.08	B	BuildKit Replaces Kaniko as Default for Container Images	61	SAS Decisions Runtime Builder
note	S:2025.08	B	JAVAOBJ Added to LOCKDOWN Default Blocked List	61	
note	S:2025.08	B	JAVAOBJ Added to LOCKDOWN Default Blocked List	61	Model Studio
note	S:2025.08	B	New Configuration File Format	61	SAS Data Quality
note	S:2025.08	B	Revised SAS Configurator for Open Source Transformer	61	
note	S:2025.08	B	Updated Configuration Transformer File	61	SAS SpeedyStore
note	S:2025.08	A	Continue to Use Kaniko for Container Images	61	SAS Decisions Runtime Builder
note	S:2025.08	A	Update CAS Servers	61	
page	62	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0ac1l15l27mdon1vxzkan0jaudc.htm
note	L:2025.09	C	Calico CNI Support	62	
note	L:2025.09	C	Configuration File Revision and Reformatting	62	
note	L:2025.09	C	Ingress Controller	62	
note	L:2025.09	C	Kubernetes Requirements	62	
note	L:2025.09	C	OpenShift Requirements	62	
note	L:2025.09	C	Pod Changes	62	
note	L:2025.09	C	Revised Configuration Files for Model Publish Service	62	
page	63	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n05jvxmciwaybon1288b0z1htu1t.htm
note	L:2025.09	B	Changes for Launcher Service Transformers	63	
note	L:2025.09	B	JAVAOBJ Added to LOCKDOWN Default Blocked List	63	
note	L:2025.09	B	JAVAOBJ Added to LOCKDOWN Default Blocked List	63	Model Studio
note	L:2025.09	B	Kaniko No Longer Available for Container Images	63	SAS Decisions Runtime Builder
note	L:2025.09	B	New Configuration File Format	63	SAS Data Quality
note	L:2025.09	B	New Configuration File Format	63	SAS Model Publish Service
note	L:2025.09	B	Remove Kaniko References	63	SAS Model Publish Service
note	L:2025.09	B	Revised ASTORES Transformer File	63	SAS Micro Analytic Service
note	L:2025.09	B	Revised Configuration File	63	SAS Decisions Runtime Builder
note	L:2025.09	B	Revised Configuration YAML File	63	SAS Detection Architecture
note	L:2025.09	B	Revised SAS Configurator for Open Source Transformer	63	
note	L:2025.09	B	Revised Time-Sensitive Configuration Files	63	SAS Decisions Runtime Builder
note	L:2025.09	B	Update Configuration for SAS Servers Using Kerberos on OpenShift	63	
note	L:2025.09	B	Updated CAS Host Launch Configuration Files	63	
note	L:2025.09	B	Updated Configuration Transformer File	63	SAS SpeedyStore
note	L:2025.09	B	Updated Storage Class Transformer	63	
note	L:2025.09	A	Guest Access	63	
note	L:2025.09	A	Restart the Daemon Buildkit Pod	63	SAS Decisions Runtime Builder
note	L:2025.09	A	Update CAS Servers	63	
page	64	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0j8uossum1apdn1038ilxmu5fgq.htm
note	S:2025.09	C	Calico CNI Support	64	
note	S:2025.09	C	Configuration File Revision and Reformatting	64	
note	S:2025.09	C	Ingress Requirements	64	
note	S:2025.09	C	Kubernetes Requirements	64	
note	S:2025.09	C	Pod Changes	64	
note	S:2025.09	C	Revised Configuration Files for Model Publish Service	64	
page	65	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0r2m3su802dl6n1c0sdwcd5qya5.htm
note	S:2025.09	B	New Configuration File Format	65	SAS Model Publish Service
note	S:2025.09	B	Removal of Support for Kaniko	65	SAS Decisions Runtime Builder
note	S:2025.09	B	Remove Kaniko References	65	SAS Model Publish Service
note	S:2025.09	A	Update CAS Servers	65	
page	66	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p08zfkrqpv3cegn10xoqim0ahtco.htm
note	S:2025.10	C	Pod Changes	66	
note	S:2025.10	C	Revised Configuration Files for SAS Risk Cirrus KRM Service	66	
note	S:2025.10	C	Upgraded Source Base Image	66	
page	67	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p143z5lgcubvc3n1kf6qplb1y6f4.htm
note	S:2025.10	B	New Configuration File Format	67	SAS Risk Cirrus KRM Service
note	S:2025.10	B	SAS Decisions Runtime Builder Service Merging with SAS Model Publish Service	67	SAS Decisions Runtime Builder
note	S:2025.10	A	Update CAS Servers	67	
page	68	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0o05nk2jovcoun1kvc54q3hbv8b.htm
note	S:2025.11	C	Requirements for External Language Integration	68	
note	S:2025.11	C	Revised Configuration Files for SAS Detection Architecture	68	
page	69	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1s2ui6rcxx9g2n1fgmgutliegrr.htm
note	S:2025.11	B	BuildKit Adding Default Restrictions for Sizing	69	SAS Model Publish Service
note	S:2025.11	B	New Configuration File Format	69	SAS Detection Architecture
note	S:2025.11	B	SSH Authentication with Git Requires New File	69	SAS Studio
note	S:2025.11	A	Update CAS Servers	69	
page	70	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p1j1i7cf1d952jn1xgyr633mjbra.htm
note	S:2025.12	C	Ingress Controller	70	
note	S:2025.12	C	New Architecture for SAS Workload Orchestrator	70	
note	S:2025.12	C	Pod Changes	70	
page	71	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1o46g22z2n0m8n139o6i15pl6v7.htm
note	S:2025.12	B	New Architecture for SAS Workload Orchestrator	71	
note	S:2025.12	B	Revised SAS Configurator for Open Source Transformer	71	
note	S:2025.12	B	SAS/CONNECT Spawner Requires SCC for Red Hat OpenShift	71	
note	S:2025.12	A	Update CAS Servers	71	
page	72	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0un6tc4yhl27en14tkairlhy1qb.htm
note	S:2026.01	C	Ingress Controller	72	
note	S:2026.01	C	Pod Changes	72	
page	73	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1ncdjk3fdlhh2n1q9bv6ahhplbv.htm
note	S:2026.01	B	Revised SAS Configurator for Open Source Transformer	73	
note	S:2026.01	A	Update CAS Servers	73	
page	74	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p1cw99ilf5aunin1qg6av413vwbk.htm
note	S:2026.02	C	Ingress Controller	74	
note	S:2026.02	C	Kubernetes Requirements	74	
note	S:2026.02	C	Pod Change	74	
note	S:2026.02	C	Revised Configuration Files for Backup and Restore	74	
page	75	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1jd7jd2fjxdotn1mqktmh7kkl59.htm
note	S:2026.02	B	New Configuration File Format for Backup and Restore	75	
note	S:2026.02	B	Revised SAS Configurator for Open Source Transformer	75	
note	S:2026.02	A	Update CAS Servers	75	
page	76	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p01vtmtqc316lhn1ips6ucsq8zaa.htm
note	L:2026.03	C	Ingress Controller	76	
note	L:2026.03	C	Internal OpenSearch	76	
note	L:2026.03	C	Kubernetes Requirements	76	
note	L:2026.03	C	New Architecture for SAS Workload Orchestrator	76	
note	L:2026.03	C	Pod Change	76	
note	L:2026.03	C	Pod Changes	76	
note	L:2026.03	C	Red Hat OpenShift Support	76	
note	L:2026.03	C	Requirements for External Language Integration	76	
note	L:2026.03	C	Revised Configuration Files for Backup and Restore	76	
note	L:2026.03	C	Revised Configuration Files for SAS Detection Architecture	76	
note	L:2026.03	C	Revised Configuration Files for SAS Risk Cirrus KRM Service	76	
note	L:2026.03	C	Upgraded Source Base Image	76	
page	77	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n01vdzhtoz4lk8n1fzmfw3vm5v8a.htm
note	L:2026.03	B	BuildKit Adding Default Restrictions for Sizing	77	SAS Model Publish Service
note	L:2026.03	B	New Architecture for SAS Workload Orchestrator	77	
note	L:2026.03	B	New Configuration File Format	77	SAS Detection Architecture
note	L:2026.03	B	New Configuration File Format	77	SAS Risk Cirrus KRM Service
note	L:2026.03	B	New Configuration File Format for Backup and Restore	77	
note	L:2026.03	B	New PROC R Requires Revisions to Resource File	77	
note	L:2026.03	B	Reorganized Directory Structure	77	SAS RFC Solution Configuration
note	L:2026.03	B	Revised SAS Configurator for Open Source Transformer	77	
note	L:2026.03	B	Revised odbc.ini File	77	
note	L:2026.03	B	SAS Decisions Runtime Builder Service Merging with SAS Model Publish Service	77	SAS Decisions Runtime Builder
note	L:2026.03	B	SAS/CONNECT Spawner Requires SCC for Red Hat OpenShift	77	
note	L:2026.03	B	SSH Authentication with Git Requires New File	77	SAS Studio
note	L:2026.03	B	Upgrade to OpenSearch 3.x	77	
note	L:2026.03	A	OpenSearch 3 Post-Upgrade Validation	77	
note	L:2026.03	A	Removal of System Table Storage for Context Records Replication	77	SAS Visual Investigator
note	L:2026.03	A	Update CAS Servers	77	
page	78	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1kzajp2jpkbpan1ka13arpf8dpo.htm
note	S:2026.03	C	Ingress Controller	78	
note	S:2026.03	C	Internal OpenSearch	78	
note	S:2026.03	C	Red Hat OpenShift Support	78	
page	79	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n02tdw9xc6w8h9n1teq1252svcdg.htm
note	S:2026.03	B	New PROC R Requires Revisions to Resource File	79	
note	S:2026.03	B	Reorganized Directory Structure	79	SAS RFC Solution Configuration
note	S:2026.03	B	Revised SAS Configurator for Open Source Transformer	79	
note	S:2026.03	B	Upgrade to OpenSearch 3.x	79	
note	S:2026.03	A	OpenSearch 3 Post-Upgrade Validation	79	
note	S:2026.03	A	Removal of System Table Storage for Context Records Replication	79	SAS Visual Investigator
note	S:2026.03	A	Update CAS Servers	79	
page	80	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p1wo5icfmhq412n1t05vopp4g3q6.htm
note	S:2026.04	C	SAS In-Database Technologies for Azure Synapse Analytics	80	
page	81	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1ht1vetyqinfzn1lhbc9daz9z2u.htm
note	S:2026.04	B	Password Properties Moved to Secrets	81	SAS Detection Architecture
note	S:2026.04	A	Update CAS Servers	81	
page	82	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1sf0oji8scrntn1g0y9ivfidktu.htm
note	S:2026.05	C	CAS REST API Authentication	82	
note	S:2026.05	C	Calico CNI Support	82	
note	S:2026.05	C	Ingress Controller Requirements	82	
note	S:2026.05	C	Kubernetes Requirements	82	
note	S:2026.05	C	Red Hat OpenShift Support	82	
page	83	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1nd1i0oalpjfwn14e0k1rt9ooms.htm
note	S:2026.05	A	CAS REST API Authentication	83	
note	S:2026.05	A	SAS Security Certificate Framework Can Generate RSA Key Pair and Certificate	83	
note	S:2026.05	A	Update CAS Servers	83	
page	84	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1v2102axy73ymn1ngwx3nymq0z0.htm
note	S:2026.06	C	Pod Change	84	
note	S:2026.06	C	PostgreSQL Support (External PostgreSQL Only)	84	
page	85	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1imwha4n1udpln1bp5hatfd7hbu.htm
note	S:2026.06	B	Revised odbc.ini File	85	
note	S:2026.06	A	ACCELERATOR Procedure Requires New Properties in the LIBNAME Connection to Microsoft SQL Server	85	SAS/ACCESS Interface to Microsoft SQL Server
note	S:2026.06	A	Update CAS Servers	85	
page	86	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1ukm5i84c7vxhn10u32xrq6cubh.htm
note	S:2026.07	C	Pod Changes	86	
page	87	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1tqqxhbzirihmn1lj3nnmsutvf1.htm
note	S:2026.07	B	Removal of Support for Process Orchestration and Its Internal Apache Airflow	87	
note	S:2026.07	B	Revised SAS Configurator for Open Source Transformer	87	
note	S:2026.07	B	Revised odbc.ini File	87	
note	S:2026.07	A	Removal of Support for Process Orchestration and Associated Apache Airflow Artifacts	87	
note	S:2026.07	A	Update CAS Servers	87	
page	88	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n0wh60galk740hn11wsxbgobb4iv.htm
note	S:2026.08	B	Apply and Bind New Security Context Constraint	88	SAS Model Repository Service
note	S:2026.08	B	Fast Execution Resource Management Infrastructure Changes	88	
note	S:2026.08	B	Revised odbc.ini File	88	
note	S:2026.08	A	Update CAS Servers	88	
page	89	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n0svpu7rcon540n1nelfhfhkd31j.htm
note	L:2026.09	C	CAS REST API Authentication	89	
note	L:2026.09	C	Calico CNI Support	89	
note	L:2026.09	C	Ingress Controller Requirements	89	
note	L:2026.09	C	Kubernetes Requirements	89	
note	L:2026.09	C	Kustomize Requirement	89	
note	L:2026.09	C	Library Compatibility	89	
note	L:2026.09	C	Pod Changes	89	
note	L:2026.09	C	Red Hat OpenShift Support	89	
note	L:2026.09	C	SAS Infrastructure Data Server and SAS Common Data Store	89	
page	90	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1mz08ti98whkin0zeliogfhf5m8.htm
note	L:2026.09	B	Amazon Web Services and FIPS	90	
note	L:2026.09	B	Apply and Bind New Security Context Constraint	90	SAS Model Repository Service
note	L:2026.09	B	CAS Backing Store Now the Default	90	
note	L:2026.09	B	Ensure OpenSearch Successfully Upgraded to 3.x	90	
note	L:2026.09	B	Fast Execution Resource Management Infrastructure Changes	90	
note	L:2026.09	B	Password Properties Moved to Secrets	90	SAS Detection Architecture
note	L:2026.09	B	Removal of Support for Process Orchestration and Its Internal Apache Airflow	90	
note	L:2026.09	B	Revised Container Security Transformer File	90	
note	L:2026.09	B	Revised SAS Configurator for Open Source Transformer	90	
note	L:2026.09	B	Revised database-transformer.yaml File	90	
note	L:2026.09	B	Revised odbc.ini File	90	
note	L:2026.09	B	Upgrade to PostgreSQL 17	90	
note	L:2026.09	A	ACCELERATOR Procedure Requires New Properties in the LIBNAME Connection to Microsoft SQL Server	90	SAS/ACCESS Interface to Microsoft SQL Server
note	L:2026.09	A	CAS REST API Authentication	90	
note	L:2026.09	A	OpenSearch 3 Post-Upgrade Validation	90	
note	L:2026.09	A	PostgreSQL 17 Post-Upgrade Processing	90	
note	L:2026.09	A	Removal of Support for Process Orchestration and Associated Apache Airflow Artifacts	90	
note	L:2026.09	A	SAS Security Certificate Framework Can Generate RSA Key Pair and Certificate	90	
note	L:2026.09	A	Update CAS Servers	90	
page	91	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1v0i00u5w94xrn1kckq17ry18iw.htm
note	S:2026.09	C	Ingress Controller Requirements	91	
note	S:2026.09	C	Kubernetes Requirements	91	
note	S:2026.09	C	Kustomize Requirement	91	
note	S:2026.09	C	Red Hat OpenShift Support	91	
note	S:2026.09	C	SAS Infrastructure Data Server and SAS Common Data Store	91	
page	92	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/p1j2uiz2ud0036n1qq95k9kbmy0p.htm
note	S:2026.09	B	Amazon Web Services and FIPS	92	
note	S:2026.09	B	CAS Backing Store Now the Default	92	
note	S:2026.09	B	Ensure OpenSearch Successfully Upgraded to 3.x	92	
note	S:2026.09	B	Revised Container Security Transformer File	92	
note	S:2026.09	B	Revised database-transformer.yaml File	92	
note	S:2026.09	B	Upgrade to PostgreSQL 17	92	
note	S:2026.09	A	OpenSearch 3 Post-Upgrade Validation	92	
note	S:2026.09	A	PostgreSQL 17 Post-Upgrade Processing	92	
note	S:2026.09	A	Update CAS Servers	92	
page	93	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/p1e3q5ib0e36tnn1rd6m8dow1exp.htm
note	S:2026.10	C	Red Hat OpenShift Support	93	
page	94	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1dssplcjp14e1n1axamucvps4w3.htm
note	S:2026.10	B	Amazon Web Services and FIPS	94	
note	S:2026.10	B	CAS Backing Store Now the Default	94	
note	S:2026.10	B	Revised Container Security Transformer File	94	
note	S:2026.10	B	SAS Clinical Data Transformation Deployment Location	94	SAS Clinical Data Transformation
note	S:2026.10	A	Update CAS Servers	94	
page	95	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n04feat0nv5wtin1uhvh9ixpligv.htm
note	S:2026.11	C	Authorization Rules Are Required for Custom Applications	95	
note	S:2026.11	C	Cluster Ingress	95	
note	S:2026.11	C	Credentials Service and Kubernetes Secret Management	95	
note	S:2026.11	C	Kustomize Requirement	95	
note	S:2026.11	C	Red Hat OpenShift Support	95	
page	96	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1ellgcz6w27r8n1l0lz9sq81p8o.htm
note	S:2026.11	B	Add SAS Vault Server to an Existing SAS Viya Deployment	96	
note	S:2026.11	B	Amazon Web Services and FIPS	96	
note	S:2026.11	B	CAS Backing Store Now the Default	96	
note	S:2026.11	B	SAS Migration Management Deployed By Default	96	
note	S:2026.11	A	Update CAS Servers	96	
page	97	https://go.documentation.sas.com/doc/en/itopscdc/v_083/itopswn/n1oe2sjsf8swhpn16lbs2hyxmajy.htm
note	S:2026.12	C	Red Hat OpenShift Support	97	
page	98	https://go.documentation.sas.com/doc/en/itopscdc/v_083/dplynotes/n1612lfcm29nwbn1v6kzh4vn11v6.htm
note	S:2026.12	B	Revise Parameters in kustomization.yaml File	98	SAS Event Stream Processing
note	S:2026.12	B	Revised CAS Transformer for CPU and Memory Size	98	
note	S:2026.12	B	Revised SAS Configurator for Open Source Transformer	98	
note	S:2026.12	A	Update CAS Servers	98	
path	stable	3
path	lts	1
nginxmin	S:2025.02	1.9.6
nginxmin	S:2025.05	1.10.1
nginxmin	S:2025.09	1.12.1
nginxmin	S:2026.05	1.14.0
nginxbad	S:2025.03	2025.07	1.13.0
nginxretired	S:2025.12
contourmin	S:2026.02	1.31.0
contourmin	S:2026.05	1.32.0
contourmin	S:2026.09	1.33.0
pod	S:2024.04	*	sas-text-concepts	-
pod	S:2024.04	*	sas-drive	-
pod	S:2024.05	*	sas-activities	sas-content
pod	S:2024.05	*	sas-report-operations	sas-visual-analytics
pod	S:2024.05	*	sas-category-execution-provider	sas-text-analytics-execution
pod	S:2024.05	*	sas-concept-execution-provider	sas-text-analytics-execution
pod	S:2024.05	*	sas-parse-execution-provider	sas-text-analytics-execution
pod	S:2024.05	*	sas-sentiment-execution-provider	sas-text-analytics-execution
pod	S:2024.05	*	sas-topic-execution-provider	sas-text-analytics-execution
pod	S:2024.06	*	sas-business-rules-services	sas-business-rules, sas-reference-data
pod	S:2024.06	*	sas-decisions-definitions	sas-decisions, sas-treatment-definitions
pod	S:2024.06	*	sas-forecasting-comparison	sas-forecasting
pod	S:2024.06	*	sas-forecasting-exploration	sas-forecasting
pod	S:2024.06	*	sas-forecasting-gateway	sas-forecasting
pod	S:2024.06	*	sas-forecasting-pipelines	sas-forecasting
pod	S:2024.07	*	sas-templates	sas-collaboration
pod	S:2024.07	*	sas-report-renderer	sas-report-renderers
pod	S:2024.07	*	sas-workflow	sas-workflow-engine
pod	S:2024.07	*	sas-workflow-definition-history	sas-workflow-history
pod	S:2024.07	*	sas-documents	sas-text-analytics-data
pod	S:2024.07	*	sas-terms-management	sas-text-analytics-data
pod	S:2024.07	*	sas-topic-management	sas-text-analytics-data
pod	S:2024.07	*	sas-event-stream-processing-streamviewer-app	-
pod	S:2024.08	*	sas-category-taxonomy	sas-text-analytics-taxonomies
pod	S:2024.08	*	sas-concept-taxonomy	sas-text-analytics-taxonomies
pod	S:2024.08	*	sas-folders	sas-file-store
pod	S:2024.08	*	sas-types	sas-file-store
pod	S:2024.08	*	sas-geo-enrichment	sas-geography
pod	S:2024.09	*	sas-forecasting-data-definitions	sas-forecasting
pod	S:2024.09	*	sas-forecasting-filters	sas-forecasting
pod	S:2024.09	*	sas-forecasting-events	sas-forecasting
pod	S:2024.09	*	sas-forecasting-models	sas-forecasting
pod	S:2024.09	*	sas-forecasting-overrides	sas-forecasting
pod	S:2024.10	*	sas-visual-analytics-administration	sas-visual-analytics-app
pod	S:2024.11	*	sas-links	sas-visual-analytics-app
pod	S:2024.12	StatefulSet	sas-redis-server-0	sas-redis-server
pod	S:2024.12	StatefulSet	sas-redis-server-1	sas-redis-server
pod	S:2024.12	StatefulSet	sas-redis-server-2	sas-redis-server
pod	S:2025.02	*	sas-business-rules	sas-decisions-framework
pod	S:2025.02	*	sas-reference-data	sas-decisions-framework
pod	S:2025.02	*	sas-config-reconciler	sas-configuration
pod	S:2025.06	*	sas-model-management	sas-model-manager
pod	S:2025.06	*	sas-model-repository	sas-model-manager
pod	S:2025.07	*	sas-feature-flags	sas-configuration
pod	S:2025.07	*	sas-redis-operator	-
pod	S:2025.08	*	sas-data-mining-models	sas-data-mining-project-resources
pod	S:2025.09	*	sas-decisions	sas-decisions-framework
pod	S:2025.09	*	sas-data-plans	- (SAS Data Studio retired)
pod	S:2025.09	*	sas-data-studio-app	- (SAS Data Studio retired)
pod	S:2025.09	*	sas-discovery-services	- (SAS Data Studio retired)
pod	S:2025.09	*	sas-transformations	- (SAS Data Studio retired)
pod	S:2025.10	*	sas-decisions-runtime-builder	sas-model-publish
pod	S:2025.10	*	buildkitd	sas-buildkitd
pod	S:2025.12	DaemonSet	sas-workload-orchestrator	sas-workload-orchestrator-server
pod	S:2026.01	*	sas-studio-development	sas-data-flows
pod	S:2026.02	*	sas-device-management	-
pod	S:2026.06	*	sas-drive-app	-
pod	S:2026.07	*	sas-process-orchestration	- (Process Orchestration removed)
pod	S:2026.07	*	sas-airflow*	- (Process Orchestration removed)
pod	L:2025.03	*	sas-business-rules	sas-decisions-framework
pod	L:2025.03	*	sas-reference-data	sas-decisions-framework
pod	L:2025.03	*	sas-config-reconciler	sas-configuration
pod	L:2025.03	*	sas-links	sas-visual-analytics-app
pod	L:2025.03	*	sas-visual-analytics-administration	sas-visual-analytics-app
pod	L:2025.03	StatefulSet	sas-redis-server-0	sas-redis-server
pod	L:2025.03	StatefulSet	sas-redis-server-1	sas-redis-server
pod	L:2025.03	StatefulSet	sas-redis-server-2	sas-redis-server
pod	L:2025.09	*	sas-redis-operator	-
pod	L:2025.09	*	sas-data-plans	- (SAS Data Studio retired)
pod	L:2025.09	*	sas-data-studio-app	- (SAS Data Studio retired)
pod	L:2025.09	*	sas-discovery-services	- (SAS Data Studio retired)
pod	L:2025.09	*	sas-transformations	- (SAS Data Studio retired)
pod	L:2025.09	*	sas-decisions	sas-decisions-framework
pod	L:2025.09	*	sas-data-mining-models	sas-data-mining-project-resources
pod	L:2025.09	*	sas-feature-flags	sas-configuration
pod	L:2025.09	*	sas-model-management	sas-model-manager
pod	L:2025.09	*	sas-model-repository	sas-model-manager
pod	L:2026.03	*	sas-device-management	-
pod	L:2026.03	*	sas-studio-development	sas-data-flows
pod	L:2026.03	*	sas-decisions-runtime-builder	sas-model-publish
pod	L:2026.03	*	buildkitd	sas-buildkitd
pod	L:2026.03	DaemonSet	sas-workload-orchestrator	sas-workload-orchestrator-server
pod	L:2026.09	*	sas-process-orchestration	- (Process Orchestration removed)
pod	L:2026.09	*	sas-airflow*	- (Process Orchestration removed)
pod	L:2026.09	*	sas-drive-app	-
nginxmin	L:2025.03	1.9.6
nginxbad	L:2025.03	2025.03	1.13.0
nginxretired	L:2025.03
nginxmin	L:2025.09	1.12.1
nginxmin	L:2026.03	1.14.0
contourmin	L:2026.03	1.30.0
nginxmin	L:2026.09	1.14.0
contourmin	L:2026.09	1.33.0
notewhen	L:2026.09	ACCELERATOR Procedure Requires New Properties in the LIBNAME Connection to Microsoft SQL Server	manual only if PROC ACCELERATOR runs in Azure Synapse with SAS/ACCESS Interface to Microsoft SQL Server
notewhen	S:2026.11	Add SAS Vault Server to an Existing SAS Viya Deployment	always
notewhen	L:2026.09,S:2026.09,S:2026.10,S:2026.11	Amazon Web Services and FIPS	pg external && platform aws
notewhen	S:2026.08,L:2026.09	Apply and Bind New Security Context Constraint	platform openshift && manual run kubectl get scc sas-model-repository: if it exists, apply and bind the new SCC
notewhen	S:2026.11	Authorization Rules Are Required for Custom Applications	manual only if custom applications are registered as OAuth clients (review their authorization rules)
notewhen	L:2026.03	BuildKit Adding Default Restrictions for Sizing	ref site-config/sas-model-publish/buildkit
notewhen	L:2026.09,S:2026.09,S:2026.10,S:2026.11	CAS Backing Store Now the Default	cas && ref cas-enable-default-backing-store.yaml|cas-enable-backing-store.yaml
notewhen	L:2026.09,L:2026.09	CAS REST API Authentication	cas
notewhen	L:2025.09	Calico CNI Support	manual only for upstream open-source Kubernetes with Calico (3.29 or later required)
notewhen	L:2026.09	Calico CNI Support	manual only for upstream open-source Kubernetes with Calico (3.30 or later required)
notewhen	L:2025.03	Change to CAS Backing Store Enablement	cas && casenv TK_BACKING_STORE_DIR
notewhen	L:2025.09	Changes for Launcher Service Transformers	ref launcher-user-process-limit.yaml|launcher-super-user-process-limit.yaml
notewhen	S:2026.11	Cluster Ingress	manual only if a Kubernetes Gateway API implementation is planned for ingress
notewhen	L:2025.09	Configuration File Revision and Reformatting	always
notewhen	L:2025.03	Configure the Multi-Language Python Library for the Enhanced SAS Compute Server	manual only if Python is wanted in the SAS Compute Server and is not configured yet
notewhen	S:2026.11	Credentials Service and Kubernetes Secret Management	always
notewhen	L:2025.03	Delete espserver Before the Update	workload sas-event-stream-processing*|sas-esp-operator
notewhen	L:2025.03	Enable Risk Cirrus Objects Features	ref site-config/risk-cirrus-builder/resources/sas_risk_cirrus_builder_transform.yaml
notewhen	L:2026.09,S:2026.09	Ensure OpenSearch Successfully Upgraded to 3.x	opensearch internal
notewhen	L:2025.03	Ensure RabbitMQ Feature Flags Are Enabled	always
notewhen	S:2026.08,L:2026.09	Fast Execution Resource Management Infrastructure Changes	workload sas-fermi-redis-server && manual skip it if the serviceName of StatefulSet sas-fermi-redis-server is sas-fermi-redis-server-cluster
notewhen	L:2025.03,L:2025.09	Guest Access	manual only if guest access is enabled for SAS Job Execution Web Application
notewhen	L:2025.03	Impala ODBC Driver Client Change	contains site-config/data-access/sas-access.properties CLOUDERAIMPALAINI
notewhen	L:2025.03,L:2025.09,L:2026.03	Ingress Controller	ingress nginx
notewhen	L:2026.09,S:2026.09	Ingress Controller Requirements	requirement ingress
notewhen	L:2026.03	Internal OpenSearch	opensearch internal
notewhen	L:2025.09	JAVAOBJ Added to LOCKDOWN Default Blocked List @ Model Studio	manual only if programs use the JAVAOBJ access method
notewhen	L:2025.09	JAVAOBJ Added to LOCKDOWN Default Blocked List @ 	manual only if programs use the JAVAOBJ access method
notewhen	L:2025.09	Kaniko No Longer Available for Container Images	ref site-config/sas-decisions-runtime-builder/kaniko
notewhen	L:2025.09,L:2026.03,L:2026.09,S:2026.09	Kubernetes Requirements	requirement k8s
notewhen	L:2026.09,S:2026.09,S:2026.11	Kustomize Requirement	requirement kust
notewhen	L:2026.09	Library Compatibility	manual verify that client libraries or other components do not need the compat-openssl11 library
notewhen	L:2025.03	Multiple Configuration Definitions for SAML Identity Providers	manual check the SAML identity providers configuration for duplicate entityID values
notewhen	L:2025.03	Multiple OIDC Configurations with Same Issuer Property	manual check the OIDC configurations for duplicate issuer values
notewhen	L:2026.03,L:2026.03	New Architecture for SAS Workload Orchestrator	always
notewhen	L:2025.09	New Configuration File Format @ SAS Data Quality	ref data-quality/storageclass/storage-class-transformer.yaml
notewhen	L:2025.09	New Configuration File Format @ SAS Model Publish Service	ref site-config/sas-model-publish/git
notewhen	L:2026.03	New Configuration File Format @ SAS Detection Architecture	path site-config/sas-detection
notewhen	L:2026.03	New Configuration File Format @ SAS Risk Cirrus KRM Service	ref sas-risk-cirrus-krm/resources/krm_transform.yaml
notewhen	L:2026.03	New Configuration File Format for Backup and Restore	refsite sas-backup-pv-copy-cleanup-job-modify-resources-transformer|sas-scheduled-backup-all-sources-change-default-schedule|sas-scheduled-backup-incr-job-change-default-schedule|sas-backup-job-modify-resources-transformer|sas-common-backup-data-storage-size-transformer|sas-common-backup-data-storage-class-transformer|sas-scheduled-backup-job-change-default-backup-transformer|sas-restore-job-modify-resources-transformer|sas-migration-job-modify-resources-transformer
notewhen	L:2026.03	New PROC R Requires Revisions to Resource File	ref site-config/sas-open-source-config/r
notewhen	L:2026.03,L:2026.09,S:2026.09	OpenSearch 3 Post-Upgrade Validation	opensearch internal
notewhen	L:2025.09	OpenShift Requirements	requirement ocp
notewhen	L:2025.03	PVC Changes	ref sas-event-stream-processing-studio-app/pvc|sas-event-stream-processing-studio-app/data/data-transformer.yaml|sas-event-stream-manager-app/data/data-transformer.yaml|sas-event-stream-manager-app/pvc/pvc-transformer.yaml
notewhen	L:2026.09	Password Properties Moved to Secrets	path site-config/sas-detection/kustomization.yaml
notewhen	L:2026.03	Pod Change	pods
notewhen	L:2025.03,L:2025.09,L:2026.03,S:2026.07,L:2026.09	Pod Changes	pods
notewhen	L:2026.09,S:2026.09	PostgreSQL 17 Post-Upgrade Processing	pg internal
notewhen	L:2026.03,L:2026.09,S:2026.09,S:2026.10,S:2026.11,S:2026.12	Red Hat OpenShift Support	requirement ocp
notewhen	L:2025.03	Red Hat OpenShift and Root Routes	platform openshift && method kubectl
notewhen	S:2026.07,L:2026.09	Removal of Support for Process Orchestration and Associated Apache Airflow Artifacts	ref airflow|process-orchestration
notewhen	S:2026.07,L:2026.09	Removal of Support for Process Orchestration and Its Internal Apache Airflow	ref airflow|process-orchestration
notewhen	L:2026.03	Removal of System Table Storage for Context Records Replication	manual only if SAS Visual Investigator flows store replication records in a system table
notewhen	L:2025.09	Remove Kaniko References	ref site-config/sas-model-publish/kaniko|sas-model-publish/kaniko/kaniko-transformer.yaml
notewhen	L:2026.03	Reorganized Directory Structure	ref site-config/sas-rfc-solution-workloads/install
notewhen	L:2025.03	Required Ingress Controller Configuration	ingress nginx && nginxmin 1.12.0
notewhen	L:2026.03	Requirements for External Language Integration	manual only if Python or R is integrated (the binaries must be built for UBI9)
notewhen	L:2025.09	Restart the Daemon Buildkit Pod	ref site-config/sas-decisions-runtime-builder/buildkit
notewhen	L:2025.03	Restore Projects After Update	workload sas-event-stream-processing*|sas-esp-operator && manual only if espserver resources were saved before the update
notewhen	L:2025.03	Revise JREOPTION for Updated JDBC Data Connector	manual only if the Simba Databricks JDBC data connector is used
notewhen	L:2025.09	Revised ASTORES Transformer File	refsite astores-transformer.yaml
notewhen	L:2025.09	Revised Configuration File	ref site-config/sas-decisions-runtime-builder/buildkit
notewhen	L:2026.03	Revised Configuration Files for Backup and Restore	refsite sas-backup-pv-copy-cleanup-job-modify-resources-transformer|sas-scheduled-backup-all-sources-change-default-schedule|sas-scheduled-backup-incr-job-change-default-schedule|sas-backup-job-modify-resources-transformer|sas-common-backup-data-storage-size-transformer|sas-common-backup-data-storage-class-transformer|sas-scheduled-backup-job-change-default-backup-transformer|sas-restore-job-modify-resources-transformer|sas-migration-job-modify-resources-transformer
notewhen	L:2025.09	Revised Configuration Files for Model Publish Service	ref site-config/sas-model-publish/git
notewhen	L:2026.03	Revised Configuration Files for SAS Detection Architecture	path site-config/sas-detection
notewhen	L:2026.03	Revised Configuration Files for SAS Risk Cirrus KRM Service	ref sas-risk-cirrus-krm/resources/krm_transform.yaml
notewhen	L:2025.09	Revised Configuration YAML File	path site-config/sas-detection/detection-engine-deployment.yaml
notewhen	L:2026.09,S:2026.09,S:2026.10	Revised Container Security Transformer File	ref container-security/configmap-inputs.yaml
notewhen	L:2025.03	Revised Overlay Requires Revision to Base kustomization.yaml File	platform openshift && ref sas-model-repository/service-account/sa.yaml|sas-model-repository/service-account/sa-transformer.yaml
notewhen	L:2025.03,L:2025.09,L:2026.03,S:2026.07,L:2026.09,S:2026.12	Revised SAS Configurator for Open Source Transformer	ref change-configuration.yaml
notewhen	L:2025.09	Revised Time-Sensitive Configuration Files	ref site-config/sas-decisions-runtime-builder/buildkit
notewhen	L:2026.09,S:2026.09	Revised database-transformer.yaml File	pg external && manual open each dataserver-transformer.yaml in kustomization.yaml: replace it if it does not set sas.com~1database-server-location to external
notewhen	L:2026.03,S:2026.07,S:2026.08,L:2026.09	Revised odbc.ini File	manual run %put %quote(%sysget(ODBCINI)); in SAS Studio: if it is not /opt/sas/viya/home/lib64/accessclients/odbc.ini, revise that file
notewhen	L:2025.03	SAS Allowance for Credit Loss Configuration Changes	ref site-config/sas-risk-cirrus-acl/resources/acl_transform.yaml
notewhen	L:2025.03	SAS Asset and Liability Management Configuration Changes	ref site-config/sas-risk-cirrus-alm/resources/alm_transform.yaml
notewhen	S:2026.10	SAS Clinical Data Transformation Deployment Location	manual only if SAS Clinical Acceleration is deployed
notewhen	L:2026.03	SAS Decisions Runtime Builder Service Merging with SAS Model Publish Service	path site-config/sas-decisions-runtime-builder
notewhen	L:2025.03	SAS Dynamic Actuarial Modeling Configuration Changes	ref site-config/sas-risk-cirrus-pcpricing/resources/pcpricing_transform.yaml
notewhen	L:2025.03	SAS Expected Credit Loss Configuration Changes	ref site-config/sas-risk-cirrus-ecl/resources/ecl_transform.yaml
notewhen	L:2026.09,S:2026.09	SAS Infrastructure Data Server and SAS Common Data Store	pg internal,external
notewhen	L:2025.03	SAS Insurance Capital Management Configuration Changes	ref site-config/sas-risk-cirrus-icm/resources/icm_transform.yaml
notewhen	L:2025.03	SAS Insurance Contract Valuation Foundation Configuration Changes	ref site-config/sas-risk-cirrus-icv/resources/icv_transform.yaml
notewhen	L:2025.03	SAS Integrated Regulatory Reporting Configuration Changes	ref site-config/sas-risk-cirrus-eba/resources/eba_transform.yaml
notewhen	S:2026.11	SAS Migration Management Deployed By Default	ref scale-migration-on.yaml
notewhen	L:2025.03	SAS Model Risk Management Configuration Changes	ref site-config/sas-risk-cirrus-mrm/resources/mrm_transform.yaml
notewhen	L:2025.03	SAS Regulatory Capital Management Configuration Changes	ref site-config/sas-risk-cirrus-rcm/resources/rcm_transform.yaml
notewhen	L:2025.03	SAS Risk Cirrus Core Configuration Changes	ref site-config/sas-risk-cirrus-core/resources/core_transform.yaml
notewhen	L:2025.03	SAS Risk Factor Manager Configuration Changes	ref site-config/sas-risk-cirrus-rfm/resources/rfm_transform.yaml
notewhen	L:2025.03	SAS Risk Modeling Configuration Changes	ref site-config/sas-risk-cirrus-rm/resources/rm_transform.yaml
notewhen	L:2026.09	SAS Security Certificate Framework Can Generate RSA Key Pair and Certificate	manual optional: only to let sas-certframe generate the JWT and SAML signing key (requires an outage)
notewhen	L:2025.03	SAS Stress Testing Configuration Changes	ref site-config/sas-risk-cirrus-st/resources/st_transform.yaml
notewhen	L:2026.03	SAS/CONNECT Spawner Requires SCC for Red Hat OpenShift	platform openshift
notewhen	L:2026.03	SSH Authentication with Git Requires New File	manual only if SSH authentication with Git is used (allowGitSSHPassword in the studio service)
notewhen	L:2025.03	Save espserver Resources	workload sas-event-stream-processing*|sas-esp-operator
notewhen	L:2025.03	Time-to-Live Value for Kubernetes Jobs	always
notewhen	L:2025.03,L:2025.09,L:2026.03,S:2026.07,S:2026.08,L:2026.09,S:2026.09,S:2026.10,S:2026.11,S:2026.12	Update CAS Servers	cas && manualifref cas-auto-restart.yaml|cas-server/state-transfer CAS auto-restart or state transfer is in kustomization.yaml; skip this note with state transfer, or with auto-restart when updating with the SAS Deployment Operator or sas-orchestration
notewhen	L:2025.03,L:2025.09	Update Configuration for SAS Servers Using Kerberos on OpenShift	platform openshift && ref kerberos/sas-servers
notewhen	L:2025.03	Update Procedure for SAS SpeedyStore	ref sas-singlestore && method kubectl
notewhen	L:2025.09	Updated CAS Host Launch Configuration Files	ref cas-enable-host
notewhen	L:2025.03	Updated Configuration File	ref core_transform.yaml
notewhen	L:2025.09	Updated Configuration Transformer File	platform aws && ref site-config/sas-singlestore/sas-singlestore-cluster-config.yaml
notewhen	L:2025.03,L:2025.09	Updated Storage Class Transformer	ref change-viya-volume-storage-class.yaml
notewhen	L:2026.03	Upgrade to OpenSearch 3.x	opensearch internal
notewhen	L:2026.09,S:2026.09	Upgrade to PostgreSQL 17	pg internal
notewhen	L:2026.03	Upgraded Source Base Image	rhel7
notewhen	S:2026.12	Revised CAS Transformer for CPU and Memory Size	ref cas-manage-cpu-and-memory
notewhen	S:2026.12	Revise Parameters in kustomization.yaml File	ref sas-event-stream-processing-studio-app,|sas-event-stream-processing-studio-app)
GKI_RULES
}
# begin kviya functions
# Values of the environment details, recorded while they are printed: the text is for people, the records are for the
# other reports and for the JSON file (environmentJson). Tab-separated, in $envRecords (nothing is recorded if empty):
#   F <group> <key> <label> <value>   a line of the text (several lines with the same key: a list of lines)
#   L <group> <key> <text>            a line of a table, as printed
#   O <group> <key> <name>=<value>... an item of a list, for the JSON file only
#   V <group> <key> <value>           the value for the JSON file, when the text has more than the value
# The keys are fixed: other tools use them. A label can be reworded, a key can't.
function envRecord {
    local a line=""
    [[ -n "$envRecords" ]] || return 0
    for a in "$@"; do a="${a//$'\t'/ }"; a="${a//$'\r'/}"; line+="${line:+$'\t'}${a//$'\n'/ }"; done
    printf '%s\n' "$line" >> "$envRecords"
}
# Prints and records a value. $1: group, $2: key, $3: label (empty on continuation lines), $4: value
function envField {
    printf "%-25s %-s\n" "${3:+$3:}" "$4"
    envRecord F "$1" "$2" "$3" "$4"
}
# reports/json/environment-details_<ns>.json from the records of a namespace ($1: namespace, $2: records). See
# docs/environment-details.md.
function environmentJson {
    LC_ALL=C awk -F '\t' -v ns="$1" -v gen="$version" -v when="$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ucMasterOut"'
        BEGIN {
            # Lists: words of a value, or lines
            words["regions"] = words["zones"] = words["nodeVersions"] = words["casDiskCache"] = 1
            lines["support"] = lines["updates"] = lines["reconcile"] = 1
            ng = split("kubernetes viya", gn, " ")
            keys["kubernetes"] = "cloudPlatform regions zones apiVersion openshiftVersion nodeVersions clientVersion"
            keys["viya"] = "namespace created deploymentMethod operatorMode version support updates reconcile order siteNumber licenseExpires casMode casDiskCache sasWork platformDatabase databases tlsMode certificateGenerator ingressController ingressHost ingressCertificate storageClasses"
            objs["sasWork"] = objs["databases"] = objs["storageClasses"] = 1
        }
        function trim(v) { sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); return v }
        # "WARNING: ..." after a value (several ConfigMaps or Secrets exist) goes to the warnings
        $1 == "F" || $1 == "V" {
            v = $NF; if ($1 == "F" && match(v, / \(?WARNING: /)) {
                w = substr(v, RSTART + 1); v = substr(v, 1, RSTART - 1); if (w ~ /^\(/) { sub(/^\(/, "", w); sub(/\)$/, "", w) }
                sub(/^WARNING: /, "", w); wn[++nw] = $3 ": " w }
            if ($3 in objs) next   # its items are the O records
            if ($1 == "V") cnt[$2, $3] = 0
            val[$2, $3, ++cnt[$2, $3]] = trim(v)
        }
        $1 == "O" { o = ""; for (i = 4; i <= NF; i++) { e = index($i, "="); o = o (i > 4 ? ", " : "") jstr(substr($i, 1, e - 1)) ": " jstr(trim(substr($i, e + 1))) }
            val[$2, $3, ++cnt[$2, $3]] = "{" o "}" }
        END {
            printf "{\n  \"schema\": 1,\n  \"generator\": %s,\n  \"generated\": %s,\n  \"namespace\": %s,\n", jstr(gen), jstr(when), jstr(ns)
            for (g = 1; g <= ng; g++) {
                printf "  \"%s\": {", gn[g]; nk = split(keys[gn[g]], k, " ")
                for (i = 1; i <= nk; i++) {
                    c = cnt[gn[g], k[i]] + 0; printf "%s\n    \"%s\": ", (i > 1 ? "," : ""), k[i]
                    if (k[i] in objs) { printf "["; for (j = 1; j <= c; j++) printf "%s\n      %s", (j > 1 ? "," : ""), val[gn[g], k[i], j]; printf "%s]", (c ? "\n    " : "") }
                    else if (k[i] in words) { printf "["; n = split(val[gn[g], k[i], 1], x, " "); for (j = 1; j <= n; j++) printf "%s%s", (j > 1 ? ", " : ""), jstr(x[j]); printf "]" }
                    else if (k[i] in lines) { printf "["; for (j = 1; j <= c; j++) { v = val[gn[g], k[i], j]; printf "%s%s", (j > 1 ? ", " : ""), jstr(v) } printf "]" }
                    else printf "%s", jstr(val[gn[g], k[i], 1])
                }
                printf "\n  },\n"
            }
            printf "  \"warnings\": ["; for (i = 1; i <= nw; i++) printf "%s%s", (i > 1 ? ", " : ""), jstr(wn[i]); printf "]\n}\n"
        }' "$2"
}
# $1: namespace, $2: file for the records (optional, see envRecord)
function environmentDetails {
    # Values that are only set in some cases: they must not keep the ones of the previous namespace
    local envRecords="$2" envDatabases=() group deploymentMethod='' operatorMode='' ingressController='' batchWork='' computeWork='' connectWork='' \
        batchWorkVolumeMount='' computeWorkVolumeMount='' connectWorkVolumeMount='' scProvisioner=() scParameters=()
    if [[ -n "$envRecords" ]]; then : > "$envRecords"; fi
    # Set namespace when executing through get-k8s-info
    if [[ ! -z $1 ]]; then
        ARGNAMESPACE=$1
    fi
    # Fetch all node metadata
    nodesJson="$($KUBECTLCMD get nodes -o json 2>/dev/null)"
    # What Platform?
    if echo "$nodesJson" | grep -q '"node.openshift.io/os_id"'; then
        ocpPlatform=$($KUBECTLCMD get cm -n kube-system cluster-config-v1 -o yaml 2> /dev/null | grep -A1 '^    platform' | tail -1 | cut -d ':' -f1)
        if [[ $ocpPlatform == 'azure' ]]; then
            platform='Red Hat OpenShift (Azure)'
        elif [[ $ocpPlatform == 'aws' ]]; then
            platform='Red Hat OpenShift (AWS)'
        elif [[ $ocpPlatform == 'openstack' ]]; then
            platform='Red Hat OpenShift (OpenStack)'
        elif [[ $ocpPlatform == 'vsphere' ]]; then
            platform='Red Hat OpenShift (vSphere)'
        elif [[ $ocpPlatform == 'ovirt' ]]; then
            platform='Red Hat OpenShift (oVirt)'
        elif [[ $ocpPlatform == 'baremetal' ]]; then
            platform='Red Hat OpenShift (Bare-metal)'
        elif [[ $ocpPlatform == 'gcp' ]]; then
            platform='Red Hat OpenShift (Google Cloud)'
        elif [[ $ocpPlatform == 'none' ]]; then
            platform='Red Hat OpenShift (UPI / Custom Infrastructure)'
        elif [[ $ocpPlatform == 'equinixmetal' ]]; then
            platform='Red Hat OpenShift (Equinix Metal)'
        elif [[ $ocpPlatform == 'nutanix' ]]; then
            platform='Red Hat OpenShift (Nutanix)'
        elif [[ $ocpPlatform == 'libvirt' ]]; then
            platform='Red Hat OpenShift (Libvirt)'
        else
            platform='Red Hat OpenShift'
        fi
    elif echo "$nodesJson" | grep -q '"kubernetes.azure.com/cluster"'; then
        platform='AKS (Microsoft Azure)'
    elif echo "$nodesJson" | grep -q '"topology.k8s.aws/zone-id"'; then
        platform='EKS (Amazon AWS)'
    elif echo "$nodesJson" | grep -q '"topology.gke.io/zone"'; then
        platform='GKE (Google Cloud)'
    elif echo "$nodesJson" | grep -q '"node.kubernetes.io/instance-type"[[:space:]]*:[[:space:]]*"rke2"'; then
        platform='RKE2 (Rancher)'
    elif echo "$nodesJson" | grep -q '"node.kubernetes.io/instance-type"[[:space:]]*:[[:space:]]*"k3s"\|"k3s.io/hostname"'; then
        platform='k3s (Lightweight Kubernetes)'
    elif echo "$nodesJson" | grep -q '"microk8s.io/cluster"'; then
        platform='MicroK8s (Canonical)'
    elif echo "$nodesJson" | grep -q '"vmware.com/tanzu"\|"run.tanzu.vmware.com/cluster-name"\|"tkg.tanzu.vmware.com/cluster-name"'; then
        platform='VMware Tanzu (TKG)'
    elif echo "$nodesJson" | grep -q '"k0s.k0sproject.io/node"'; then
        platform='k0s (Mirantis)'
    elif echo "$nodesJson" | grep -q '"ibm-cloud.kubernetes.io/worker-id"'; then
        platform='IBM Cloud Kubernetes Service ("IKS")'
    elif echo "$nodesJson" | grep -q '"doks.digitalocean.com/node-id"'; then
        platform='DOKS (DigitalOcean)'
    elif echo "$nodesJson" | grep -q '"lke.linode.com/node-id"'; then
        platform='LKE (Linode)'
    elif echo "$nodesJson" | grep -q '"oke.oraclecloud.com/nodepool-id"'; then
        platform='OKE (Oracle)'
    elif echo "$nodesJson" | grep -q '"ack.aliyun.com/nodepool-id"'; then
        platform='ACK (Alibaba)'
    elif echo "$nodesJson" | grep -q '"cce.cloud.huawei.com/node-id"'; then
        platform='CCE (Huawei)'
    elif echo "$nodesJson" | grep -q '"tke.cloud.tencent.com/node-id"'; then
        platform='TKE (Tencent)'
    elif echo "$nodesJson" | grep -q '"platform9.com/cluster"\|"platform9.io/cluster"'; then
        platform='PMK (Platform9)'
    elif echo "$nodesJson" | grep -q '"juju.is/unit"'; then
        platform='CK - Charmed Kubernetes (Canonical)'
    elif $KUBECTLCMD get cm -n kube-system kubeadm-config >/dev/null 2>&1; then
        platform='Upstream Kubernetes / Bare-metal'
    else
        platform='Unknown Kubernetes Distribution'
    fi
    # Was the IaC used?
    if $KUBECTLCMD -n kube-system get cm sas-iac-buildinfo > /dev/null 2>&1; then
        platform="$platform - Infrastructure as Code (IaC)"
    fi
    # What Region(s)?
    platformRegions=$($KUBECTLCMD get node -o jsonpath={'.items[*].metadata.labels.topology\.kubernetes\.io/region'} 2> /dev/null | tr ' ' '\n' | sort -u | tr '\n' ' ')
    # What Zone(s)?
    platformZones=$($KUBECTLCMD get node -o jsonpath={'.items[*].metadata.labels.topology\.kubernetes\.io/zone'} 2> /dev/null | tr ' ' '\n' | sort -u | tr '\n' ' ')
    # What Kubernetes Version?
    apiVersion=$($KUBECTLCMD version -o yaml 2>/dev/null | grep serverVersion -A9 | grep gitVersion | cut -d ' ' -f4 | cut -d '+' -f1)
    ocpVersion=$($KUBECTLCMD version -o yaml 2>/dev/null | grep openshiftVersion | cut -d ' ' -f2)
    serverVersion=$($KUBECTLCMD get node -o jsonpath={'.items[*].status.nodeInfo.kubeletVersion'} 2> /dev/null | tr ' ' '\n' | cut -d '+' -f1 | sort -u | tr '\n' ' ')
    clientVersion=$($KUBECTLCMD version -o yaml 2>/dev/null | grep clientVersion -A9 | grep gitVersion | cut -d ' ' -f4 | cut -d '+' -f1 | cut -d '-' -f1)

    # Viya Details
    # Age
    namespaceCreateDt=$($KUBECTLCMD get ns $ARGNAMESPACE -o jsonpath='{.metadata.creationTimestamp}' 2> /dev/null | cut -d 'T' -f1)
    # Version
    deploymentCm=($($KUBECTLCMD get cm -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' sas-deployment-metadata-' | sort -k1 -t ' ' -r | awk '{print $2}'))
    viyaCadence=$($KUBECTLCMD -n $ARGNAMESPACE get cm ${deploymentCm[0]} -o jsonpath='{.data.SAS_CADENCE_DISPLAY_NAME}' 2> /dev/null)
    viyaRelease=$($KUBECTLCMD -n $ARGNAMESPACE get cm ${deploymentCm[0]} -o jsonpath='{.data.SAS_CADENCE_RELEASE}' 2> /dev/null)
    # Support level, updates and reconcile (SASDeployment status, or the end of Standard Support estimated from the release)
    viyaCadenceId=$($KUBECTLCMD -n $ARGNAMESPACE get cm ${deploymentCm[0]} -o jsonpath='{.data.SAS_CADENCE_NAME}{" "}{.data.SAS_CADENCE_VERSION}' 2> /dev/null | LC_ALL=C awk "$ucAwkRel"'{ print relid($1, $2) }')
    viyaSupport=$(ucSasDeploymentStatus $ARGNAMESPACE | ucSupportStatus "$viyaCadenceId" "${ucToday:-$(date -u +%Y-%m-%d)}" "$(tr ' ' '\n' <<< "$serverVersion" | LC_ALL=C awk -F . '/^v[0-9]/ { sub(/^v/, ""); print $1 "." $2 }' | sort -u | tr '\n' ' ' | sed 's/ $//')" \
        "$(awk -F . 'NF > 1 { print $1 "." $2 }' <<< "$ocpVersion")")
    if [[ ${#deploymentCm[@]} -gt 1 ]]; then
        viyaVersion="$viyaCadence (Release $viyaRelease) WARNING: Multiple sas-deployment-metadata ConfigMap exist. The information was captured from ${deploymentCm[0]}"
    else
        viyaVersion="$viyaCadence (Release $viyaRelease)"
    fi
    # Deployment Method
    if $KUBECTLCMD -n $ARGNAMESPACE get cm sas-deployment-buildinfo > /dev/null 2>&1; then
        deploymentMethod='dac'
    fi
    if [[ $($KUBECTLCMD -n $ARGNAMESPACE get sasdeployment -o name 2> /dev/null | wc -l) -gt 0 ]]; then
        if [[ $deploymentMethod == 'dac' ]]; then
            deploymentMethod='DaC Github Project (SAS Deployment Operator)'
        else
            deploymentMethod='SAS Deployment Operator'
        fi
        if [[ -z $sasoperatorns ]]; then
            sasoperatorns=($($KUBECTLCMD get deploy -l 'app.kubernetes.io/name=sas-deployment-operator' --all-namespaces --no-headers 2> /dev/null | awk '{print $1}' | sort | uniq))
        fi
        if [[ ! -z ${sasoperatorns[*]} ]]; then
            # Look for Cluster-Wide operators
            for sasoperns in ${sasoperatorns[@]}; do
                if [[ $($KUBECTLCMD -n $sasoperns get deploy -l 'app.kubernetes.io/name=sas-deployment-operator' -o jsonpath='{.items[0].spec.template.spec.containers[].env[1].valueFrom}' 2> /dev/null) == '' ]]; then
                    operatorMode="Cluster-Wide (namespace: $sasoperns)"
                    break
                fi
            done
            if [[ -z $operatorMode ]]; then
                # Look for an operator in current namespace
                if [[ " ${sasoperatorns[@]} " =~ " $ARGNAMESPACE " ]]; then
                    operatorMode="Namespace"
                fi
            fi
        fi
        if [[ -z $operatorMode ]]; then
            operatorMode='ERROR: SAS Deployment Operator Not Found!'
        fi
    else
        if [[ $deploymentMethod == 'dac' ]]; then
            deploymentMethod='DaC Github Project (sas-orchestration)'
        else
            deploymentMethod='Manual / sas-orchestration'
        fi
    fi
    # Ingress
    if $KUBECTLCMD -n $ARGNAMESPACE get route sas-logon-app > /dev/null 2>&1; then
        ingressController='HAProxy Router (OpenShift)'
    elif $KUBECTLCMD -n $ARGNAMESPACE get ingress sas-logon-app > /dev/null 2>&1; then
        ingressController='NGINX Ingress Controller'
    elif $KUBECTLCMD -n $ARGNAMESPACE get httpproxy sas-logon-app > /dev/null 2>&1; then
        ingressController='Contour HTTPProxy'
    fi
    ingressCm=($($KUBECTLCMD get cm -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' ingress-input-' | sort -k1 -t ' ' -r | awk '{print $2}'))
    viyaIngress=$($KUBECTLCMD -n $ARGNAMESPACE get cm ${ingressCm[0]} -o jsonpath='{.data.INGRESS_HOST}' 2> /dev/null)
    if [[ ${#ingressCm[@]} -gt 1 ]]; then
        viyaIngress="$viyaIngress (WARNING: Multiple ingress-input ConfigMap exist. The information was captured from ${ingressCm[0]})"
    fi
    tlsMode=$($KUBECTLCMD -n $ARGNAMESPACE get deploy sas-logon-app -o jsonpath='{.metadata.annotations.sas\.com/tls-mode}' 2> /dev/null)
    if [[ $? -eq 0 && -z $tlsMode ]]; then tlsMode='No TLS'; fi
    # Ingress Certificate
    ingressCertificateSecret=($($KUBECTLCMD get secret -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' sas-ingress-certificate' | sort -k1 -t ' ' -r | awk '{print $2}'))
    if [[ ${#ingressCertificateSecret[@]} -gt 0 ]]; then
        if openssl x509 -text -noout <<< $($KUBECTLCMD -n $ARGNAMESPACE get secret ${ingressCertificateSecret[0]} -o jsonpath='{.data.tls\.crt}' 2> /dev/null | base64 -d 2> /dev/null) | grep 'Issuer: ' | grep sas-viya-root-ca-certificate > /dev/null ; then
            ingressCertificate='Generated'
        else
            ingressCertificate='Customer Provided'
        fi
    else
        ingressCertificate=''
    fi
    if [[ ${#ingressCertificateSecret[@]} -gt 1 ]]; then
        ingressCertificate="$ingressCertificate (WARNING: Multiple sas-ingress-certificate Secret exist. The information was captured from ${ingressCertificateSecret[0]})"
    fi
    # Order
    lifecycleSecret=($($KUBECTLCMD get secret -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' sas-lifecycle-image-' | sort -k1 -t ' ' -r | awk '{print $2}'))
    viyaOrder=$($KUBECTLCMD -n $ARGNAMESPACE get secret ${lifecycleSecret[0]} -o jsonpath='{.data.username}' 2> /dev/null | base64 -d 2> /dev/null)
    if [[ ${#lifecycleSecret[@]} -gt 1 ]]; then
        viyaOrder="$viyaOrder (WARNING: Multiple sas-lifecycle-image Secret exist. The information was captured from ${lifecycleSecret[0]})"
    fi
    # Site Number
    licenseSecret=($($KUBECTLCMD get secret -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' sas-license-' | sort -k1 -t ' ' -r | awk '{print $2}'))
    viyaSiteNum=$($KUBECTLCMD -n $ARGNAMESPACE get secret ${licenseSecret[0]} -o jsonpath='{.data.SAS_LICENSE}' 2> /dev/null | base64 -d 2> /dev/null | cut -d '.' -f2 | base64 -d 2> /dev/null | tr ',' '\n' | grep '^"siteNumber":"' | cut -d '"' -f4)
    if [[ ${#licenseSecret[@]} -gt 1 ]]; then
        viyaSiteNum="$viyaSiteNum (WARNING: Multiple sas-license Secret exist. The information was captured from ${licenseSecret[0]})"
    fi
    # License Expiration
    viyaExpiration=$($KUBECTLCMD -n $ARGNAMESPACE get secret ${licenseSecret[0]} -o jsonpath='{.data.SAS_LICENSE}' 2> /dev/null | base64 -d 2> /dev/null | cut -d '.' -f2 | base64 -d 2> /dev/null | tr ' ' '\n' | grep '^EXPIRE=' | cut -d "'" -f2)
    if [[ ${#licenseSecret[@]} -gt 1 ]]; then
        viyaExpiration="$viyaExpiration (WARNING: Multiple sas-license Secret exist. The information was captured from ${licenseSecret[0]})"
    fi
    # SAS Infrastructure Data Server (DataServer CRs: sas-platform-*, sas-cds-* and sas-system-*, which is non-production as of 2026.11)
    # Internal Crunchy Data PostgreSQL has no annotations, external PostgreSQL has 'database-server-location: external'
    # and Oracle (2026.09+) also has 'database-server-type: oracle'
    viyaDataServers=()
    while IFS='|' read -r dsName dsType dsLocation dsHost dsPort; do
        if [[ -z $dsName ]]; then continue; fi
        if [[ -z $dsType ]]; then
            case $dsName in
                *-oracle) dsType='oracle' ;;
                *-postgres) dsType='postgres' ;;
            esac
        fi
        case ${dsType,,} in
            oracle) dsType='Oracle' ;;
            postgres|postgresql) dsType='PostgreSQL' ;;
            '') dsType='Unknown type' ;;
        esac
        dsWhere='external'
        if [[ ${dsLocation,,} == 'external' ]]; then
            dsLocation="External ($dsHost:$dsPort)"
        elif [[ -z $dsLocation && $dsHost == sas-crunchy-* ]]; then
            dsLocation='Internal Crunchy Data'; dsWhere='internal'
            if [[ $hasCrunchyDataCRD == v[0-9]* ]]; then dsLocation="$dsLocation ($hasCrunchyDataCRD)"; fi
        elif [[ -z $dsLocation ]]; then
            dsLocation="External ($dsHost:$dsPort)"
        else
            dsWhere="${dsLocation,,}"
            dsLocation="$dsLocation ($dsHost:$dsPort)"
        fi
        case $dsName in
            sas-platform-*) dsRole='1|Platform Database:' ;;
            sas-system-*) dsRole='3|System Database:' ;;
            sas-cds-*) dsRole='2|CDS Database:' ;;
            *) dsRole="4|Database ($dsName):" ;;
        esac
        viyaDataServers+=("$dsRole|$dsType - $dsLocation")
        envDatabases+=("$dsRole|$dsName|$dsType|$dsWhere|$dsHost|$dsPort")
    done < <($KUBECTLCMD -n $ARGNAMESPACE get dataservers -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.annotations.sas\.com/database-server-type}{"|"}{.metadata.annotations.sas\.com/database-server-location}{"|"}{.spec.registrations[0].host}{"|"}{.spec.registrations[0].port}{"\n"}{end}' 2> /dev/null)
    if [[ ${#viyaDataServers[@]} -gt 0 ]]; then
        readarray -t viyaDataServers < <(printf '%s\n' "${viyaDataServers[@]}" | sort -t '|' -k1,1 -k2,2)
    else
        viyaDataServers=('1|Platform Database:|Not found')
    fi
    # CAS
    casMode=$($KUBECTLCMD -n $ARGNAMESPACE get casdeployment default -o jsonpath='{.spec.workers}' 2> /dev/null)
    if [[ $casMode -eq 0 ]]; then
        casMode='SMP'
    else
        casMode="MPP ($casMode Workers)"
    fi
    casCacheDirs=($($KUBECTLCMD -n $ARGNAMESPACE get casdeployment default -o jsonpath='{.spec.controllerTemplate.spec.containers[0].env[?(@.name=="CASENV_CAS_DISK_CACHE")].value}' 2> /dev/null | tr ':' '\n'))
    casCacheVolumeMounts=()
    if [[ -z $casCacheDirs ]]; then
	    casCacheVolumeMounts=($($KUBECTLCMD -n $ARGNAMESPACE get casdeployment default -o jsonpath='{.spec.controllerTemplate.spec.containers[0].volumeMounts[?(@.mountPath=="/cas/cache")].name}' 2> /dev/null))
    else
        casCacheDirCount=0
        for casCacheDir in ${casCacheDirs[@]}; do
            while [[ -z ${casCacheVolumeMounts[$casCacheDirCount]} && ! -z $casCacheDir ]]; do
                casCacheVolumeMounts[$casCacheDirCount]=$($KUBECTLCMD -n $ARGNAMESPACE get casdeployment default -o jsonpath="{.spec.controllerTemplate.spec.containers[0].volumeMounts[?(@.mountPath=='$casCacheDir')].name}" 2> /dev/null)
                casCacheDir=${casCacheDir%/*}
            done
            casCacheDirCount=$[ $casCacheDirCount + 1 ]
        done
    fi
    casCacheVolumeTypes=()
    if [[ ! -z $casCacheVolumeMounts ]]; then
        for casCacheVolumeMount in ${casCacheVolumeMounts[@]}; do
            casCacheVolumeTypes+=($($KUBECTLCMD -n $ARGNAMESPACE get casdeployment default -o jsonpath="{.spec.controllerTemplate.spec.volumes[?(@.name=='$casCacheVolumeMount')]}" 2> /dev/null | tr ',' '\n' | grep -v '"name":"' | head -1 | cut -d '"' -f2))
        done
    else
        casCacheVolumeTypes[0]='missing'
    fi
    casCacheVolumeTypes="$(tr ' ' '\n' <<< ${casCacheVolumeTypes[@]} | sort -u | tr '\n' ' ')"
    # Work
    sharedConfigCm=($($KUBECTLCMD get cm -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' sas-shared-config-' | sort -k1 -t ' ' -r | awk '{print $2}'))
    allowAdminScripts=$($KUBECTLCMD -n $ARGNAMESPACE get cm ${sharedConfigCm[0]} -o jsonpath='{.data.SAS_ALLOW_ADMIN_SCRIPTS}' 2> /dev/null)
    if [[ $allowAdminScripts == 'true' ]]; then
        # Look for SAS Work customizations in consul
        batchWork=($($KUBECTLCMD -n $ARGNAMESPACE exec sas-consul-server-0 -c sas-consul-server -- bash -c "export CONSUL_HTTP_ADDR=\$SAS_URL_SERVICE_SCHEME://localhost:8500;/opt/sas/viya/home/bin/sas-bootstrap-config kv read 'config/batch/sas.batch.server/startup_commands/contents'" 2> /dev/null | grep -v '^[[:space:]]*#' | grep 'SASWORKDIR=' | cut -d '=' -f2 | sed 's/[ #].*//'))
        if [[ -z $batchWork ]]; then
            batchWork=($($KUBECTLCMD -n $ARGNAMESPACE exec sas-consul-server-0 -c sas-consul-server -- bash -c "export CONSUL_HTTP_ADDR=\$SAS_URL_SERVICE_SCHEME://localhost:8500;/opt/sas/viya/home/bin/sas-bootstrap-config kv read 'config/batch/sas.batch.server/startup_commands/contents'" 2> /dev/null | grep -v '^[[:space:]]*#' | grep 'SAS_SPRE_VAR_PATH=' | cut -d '=' -f2 | sed 's/[ #].*//'))
        fi
        computeWork=($($KUBECTLCMD -n $ARGNAMESPACE exec sas-consul-server-0 -c sas-consul-server -- bash -c "export CONSUL_HTTP_ADDR=\$SAS_URL_SERVICE_SCHEME://localhost:8500;/opt/sas/viya/home/bin/sas-bootstrap-config kv read 'config/compute/sas.compute.server/startup_commands/contents'" 2> /dev/null | grep -v '^[[:space:]]*#' | grep 'COMPUTESERVER_TMP_PATH=' | cut -d '=' -f2 | sed 's/[ #].*//'))
        connectWork=($($KUBECTLCMD -n $ARGNAMESPACE exec sas-consul-server-0 -c sas-consul-server -- bash -c "export CONSUL_HTTP_ADDR=\$SAS_URL_SERVICE_SCHEME://localhost:8500;/opt/sas/viya/home/bin/sas-bootstrap-config kv read 'config/connect-spawner-viya/sas.connect.server/startup_commands/contents'" 2> /dev/null | grep -v '^[[:space:]]*#' | grep 'CONNECTSERVER_TMP_PATH=' | cut -d '=' -f2 | sed 's/[ #].*//'))
    fi
    # Look for SAS Work customizations in PodTemplates
    # sas.batch.server
    if [[ -z $batchWork ]]; then
        batchWork=($($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-batch-pod-template -o jsonpath='{.template.spec.containers[?(@.name=="sas-programming-environment")].env[?(@.name=="SASWORKDIR")].value}' 2> /dev/null))
    fi
    if [[ -z $batchWork ]]; then
        batchWork=($($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-batch-pod-template -o jsonpath='{.template.spec.containers[?(@.name=="sas-programming-environment")].env[?(@.name=="SAS_SPRE_VAR_PATH")].value}' 2> /dev/null))
    fi
    if [[ -z $batchWork ]]; then
        batchWork='/opt/sas/viya/config/var'
    elif [[ ${batchWork[-1]: -1} == '/' ]]; then
        batchWork=${batchWork[-1]::-1}
    else
        batchWork=${batchWork[-1]}
    fi
    # sas.compute.server
    if [[ -z $computeWork ]]; then
        computeWork=($($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-compute-job-config -o jsonpath='{.template.spec.containers[?(@.name=="sas-programming-environment")].env[?(@.name=="COMPUTESERVER_VAR_PATH")].value}' 2> /dev/null))
    fi
    if [[ -z $computeWork ]]; then
        computeWork='/opt/sas/viya/config/var'
    elif [[ ${computeWork[-1]: -1} == '/' ]]; then
        computeWork=${computeWork[-1]::-1}
    else
        computeWork=${computeWork[-1]}
    fi
    # sas.connect.server
    if [[ -z $connectWork ]]; then
        connectWork=($($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-connect-pod-template -o jsonpath='{.template.spec.containers[?(@.name=="sas-programming-environment")].env[?(@.name=="CONNECTSERVER_TMP_PATH")].value}' 2> /dev/null))
    fi
    if [[ -z $connectWork ]]; then
        connectWork='/opt/sas/viya/config/var'
    elif [[ ${connectWork[-1]: -1} == '/' ]]; then
        connectWork=${connectWork[-1]::-1}
    else
        connectWork=${connectWork[-1]}
    fi
    while [[ -z $batchWorkVolumeMount && ! -z $batchWork ]]; do
        batchWorkVolumeMount=$($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-batch-pod-template -o jsonpath="{.template.spec.containers[0].volumeMounts[?(@.mountPath=='$batchWork')].name}" 2> /dev/null)
        batchWork=${batchWork%/*}
    done
    while [[ -z $computeWorkVolumeMount && ! -z $computeWork ]]; do
        computeWorkVolumeMount=$($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-compute-job-config -o jsonpath="{.template.spec.containers[0].volumeMounts[?(@.mountPath=='$computeWork')].name}" 2> /dev/null)
        computeWork=${computeWork%/*}
    done
    while [[ -z $connectWorkVolumeMount && ! -z $connectWork ]]; do
        connectWorkVolumeMount=$($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-connect-pod-template -o jsonpath="{.template.spec.containers[0].volumeMounts[?(@.mountPath=='$connectWork')].name}" 2> /dev/null)
        connectWork=${connectWork%/*}
    done

    if [[ ! -z $batchWorkVolumeMount ]]; then
        batchWorkVolumeType=$($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-batch-pod-template -o jsonpath="{.template.spec.volumes[?(@.name=='$batchWorkVolumeMount')]}" 2> /dev/null | tr ',' '\n' | grep -v '"name":"' | head -1 | cut -d '"' -f2)
    else
        batchWorkVolumeType='missing'
    fi
    if [[ ! -z $computeWorkVolumeMount ]]; then
        computeWorkVolumeType=$($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-compute-job-config  -o jsonpath="{.template.spec.volumes[?(@.name=='$computeWorkVolumeMount')]}" 2> /dev/null | tr ',' '\n' | grep -v '"name":"' | head -1 | cut -d '"' -f2)
    else
        computeWorkVolumeType='missing'
    fi
    if [[ ! -z $connectWorkVolumeMount ]]; then
        connectWorkVolumeType=$($KUBECTLCMD -n $ARGNAMESPACE get podtemplate sas-connect-pod-template -o jsonpath="{.template.spec.volumes[?(@.name=='$connectWorkVolumeMount')]}" 2> /dev/null | tr ',' '\n' | grep -v '"name":"' | head -1 | cut -d '"' -f2)
    else
        connectWorkVolumeType='missing'
    fi
    # Certificate Generator
    certframeCm=($($KUBECTLCMD get cm -n $ARGNAMESPACE -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2> /dev/null | grep ' sas-certframe-user-config-' | sort -k1 -t ' ' -r | awk '{print $2}'))
    viyaCertGenerator=$($KUBECTLCMD -n $ARGNAMESPACE get cm ${certframeCm[0]} -o jsonpath='{.data.SAS_CERTIFICATE_GENERATOR}' 2> /dev/null)
    if [[ ${#certframeCm[@]} -gt 1 ]]; then
        viyaCertGenerator="$viyaCertGenerator (WARNING: Multiple sas-certframe-user-config ConfigMap exist. The information was captured from ${certframeCm[0]})"
    fi
    #Storage Classes
    scVarLen=(0 0)
    scNames=($($KUBECTLCMD -n $ARGNAMESPACE get pvc -o jsonpath='{.items[*].spec.storageClassName}' 2> /dev/null | tr ' ' '\n' | sort -u))
    for scIndex in ${!scNames[@]}; do
        if [ $[ ${#scNames[$scIndex]} + 2 ] -gt ${scVarLen[0]} ]; then
            scVarLen[0]=$[ ${#scNames[$scIndex]} + 2 ]
        fi
        # One lookup per storage class; one referenced by a PVC that doesn't exist is reported as NOT FOUND
        if scData=$($KUBECTLCMD get sc "${scNames[$scIndex]}" -o jsonpath='{.provisioner}{"\t"}{.parameters}' 2>> "$logfile"); then
            scProvisioner[scIndex]="${scData%%$'\t'*}"
            scParameters[scIndex]="${scData#*$'\t'}"
        else
            scProvisioner[scIndex]='STORAGE CLASS NOT FOUND'
            scParameters[scIndex]=''
        fi
        if [ $[ ${#scProvisioner[$scIndex]} + 2 ] -gt ${scVarLen[1]} ]; then
            scVarLen[1]=$[ ${#scProvisioner[$scIndex]} + 2 ]
        fi
    done
    # Print Report
    group='kubernetes'
    echo -e "\nKubernetes Cluster"
    echo -e "------------------"
    envField $group cloudPlatform 'Cloud Platform' "$platform"
    envField $group regions 'Region(s)' "$platformRegions"
    envField $group zones 'Zone(s)' "$platformZones"
    if [[ -z $ocpVersion ]]; then
        envField $group apiVersion 'Kubernetes API' "$apiVersion"
    else
        envField $group apiVersion 'Kubernetes API' "$apiVersion (OpenShift $ocpVersion)"
        envRecord V $group apiVersion "$apiVersion"
        envRecord V $group openshiftVersion "$ocpVersion"
    fi
    envField $group nodeVersions 'Kubernetes Servers' "$serverVersion"
    envField $group clientVersion 'Kubernetes Client' "$clientVersion"
    group='viya'
    echo -e "\nViya Environment"
    echo -e "----------------"
    envField $group namespace 'Namespace' "$ARGNAMESPACE"
    envField $group created 'Created' "$namespaceCreateDt"
    envField $group deploymentMethod 'Deployment Method' "$deploymentMethod"
    if [[ $deploymentMethod =~ 'SAS Deployment Operator' ]]; then
        envField $group operatorMode 'Operator Mode' "$operatorMode"
    fi
    envField $group version 'Version' "$viyaVersion"
    while IFS= read -r text; do
        label="${text%%$'\t'*}"; text="${text#*$'\t'}"
        if [[ -n "$label" ]]; then supportKey="${label,,}"; fi
        [[ -n "$text" ]] && envField $group "$supportKey" "$label" "$text"
    done <<< "$viyaSupport"
    envField $group order 'Order' "$viyaOrder"
    envField $group siteNumber 'Site Number' "$viyaSiteNum"
    envField $group licenseExpires 'License Expires' "$viyaExpiration"
    envField $group casMode 'CAS Mode' "$casMode"
    envField $group casDiskCache 'CAS Disk Cache' "$casCacheVolumeTypes"
    envField $group sasWork 'SAS Work' "sas-batch: $batchWorkVolumeType   sas-compute: $computeWorkVolumeType   sas-connect: $connectWorkVolumeType"
    envRecord O $group sasWork "server=sas-batch" "volumeType=$batchWorkVolumeType"
    envRecord O $group sasWork "server=sas-compute" "volumeType=$computeWorkVolumeType"
    envRecord O $group sasWork "server=sas-connect" "volumeType=$connectWorkVolumeType"
    for dataServer in "${viyaDataServers[@]}"; do
        case $dataServer in 1*) dsKey='platformDatabase' ;; 2*) dsKey='cdsDatabase' ;; 3*) dsKey='systemDatabase' ;; *) dsKey='database' ;; esac
        dataServer="${dataServer#*|}"; label="${dataServer%%|*}"
        envField $group $dsKey "${label%:}" "${dataServer#*|}"
    done
    if [[ ${#envDatabases[@]} -gt 0 ]]; then
        while IFS='|' read -r dsOrder _ dsName dsType dsWhere dsHost dsPort; do
            case $dsOrder in 1) dsRole='platform' ;; 2) dsRole='cds' ;; 3) dsRole='system' ;; *) dsRole='other' ;; esac
            envRecord O $group databases "name=$dsName" "role=$dsRole" "type=$dsType" "location=$dsWhere" "host=$dsHost" "port=$dsPort"
        done < <(printf '%s\n' "${envDatabases[@]}" | sort -t '|' -k1,1 -k2,2)
    fi
    envField $group tlsMode 'TLS Mode' "$tlsMode"
    envField $group certificateGenerator 'Certificate Generator' "$viyaCertGenerator"
    envField $group ingressController 'Ingress Controller' "$ingressController"
    envField $group ingressHost 'Ingress Host' "$viyaIngress"
    envField $group ingressCertificate 'Ingress Certificate' "$ingressCertificate"
    echo -e "Storage Classes in Use:\n"
    scLines=()
    printf -v scLines[0] "  %-${scVarLen[0]}s %-${scVarLen[1]}s %-s" 'NAME' 'PROVISIONER' 'PARAMETERS'
    printf -v scLines[1] "  %-${scVarLen[0]}s %-${scVarLen[1]}s %-s" '----' '-----------' '----------'
    for scIndex in ${!scNames[@]}; do
        printf -v scLines[scIndex+2] "  %-${scVarLen[0]}s %-${scVarLen[1]}s %-s" "${scNames[$scIndex]}" "${scProvisioner[$scIndex]}" "${scParameters[$scIndex]}"
        envRecord O $group storageClasses "name=${scNames[$scIndex]}" "provisioner=${scProvisioner[$scIndex]}" "parameters=${scParameters[$scIndex]}"
    done
    for scLine in "${scLines[@]}"; do printf '%s\n' "$scLine"; envRecord L $group storageClasses "$scLine"; done
}
function nodeMon {
    ## Node Monitoring

    if [ "$ARGPLAYBACK" == 'false' ]; then 
        $KUBECTLCMD get node > $TEMPDIR/.kviya/work/getnodes.out 2> /dev/null
        $KUBECTLCMD describe node > $TEMPDIR/.kviya/work/nodes-describe.out 2> /dev/null
        $KUBECTLCMD top node > $TEMPDIR/.kviya/work/nodesTop.out 2> /dev/null
    fi

    csplit --prefix $TEMPDIR/.kviya/work/k8snode --quiet --suppress-matched -z $TEMPDIR/.kviya/work/nodes-describe.out "/^$/" '{*}'

    nodeCount=0
    for file in $(ls $TEMPDIR/.kviya/work/k8snode*); do
        nodeFiles[$nodeCount]=$file
        nodeNames[$nodeCount]=$(grep ^Name: $file | grep ^Name: | awk '{print $2}')
        nodeStatuses[$nodeCount]=$(grep "${nodeNames[$nodeCount]} " $TEMPDIR/.kviya/work/getnodes.out | awk '{print $2}')
        nodeTaints[$nodeCount]=$(grep '  workload.sas.com/class' $file | grep NoSchedule | cut -d '=' -f2 | cut -d ':' -f1)
        nodeLabels[$nodeCount]=$(grep '  workload.sas.com/class' $file | grep -v NoSchedule | cut -d '=' -f2)
        zone=$(grep '  topology.kubernetes.io/zone' $file | cut -d '=' -f2)
        region=$(grep '  topology.kubernetes.io/region' $file | cut -d '=' -f2)
        if [[ $zone =~ $region ]]; then 
            nodeZone[$nodeCount]=$zone
        elif [[ ! -z $zone && ! -z $region ]]; then
            nodeZone[$nodeCount]=$region-$zone
        fi
        nodeVm[$nodeCount]=$(grep '  node.kubernetes.io/instance-type' $file | cut -d '=' -f2)
        for condition in $(grep 'NetworkUnavailable\|MemoryPressure\|DiskPressure\|PIDPressure\|Unschedulable' $file | grep -i true | awk -F'[:]' '{print $1}' | awk '{print $1}'); do
            if [ ${#nodeConditions[$nodeCount]} = 0 ]; then 
                nodeConditions[$nodeCount]=$condition
            else 
                nodeConditions[$nodeCount]=${nodeConditions[$nodeCount]},$condition
            fi
        done
        nodePods[$nodeCount]=$(grep 'Non-terminated Pods' $file | awk -F' *[( ]' '{print $3}')/$(awk '/Allocatable:/, /pods/' $file | grep pods | awk -F' *' '{print $3}')
        nodeResources[$nodeCount]=$(grep -A5 'Allocated resources' $file | tail -2 | awk '{print $2, $3}' | tr '\n' '\t' | tr '()' ' ' | awk '{if ($3 ~ /Mi/) print $1, $2, "/", $4, $3; else if ($3 ~ /Ki/) print $1, $2, "/", $4, int( int($3) / 1024 )"Mi"; else if ($3 ~ /Gi/) print $1, $2, "/", $4, int( int($3) * 1024 )"Mi";else print $1, $2, "/", $4, int( $3 / 1048576 )"Mi";}')
        nodeTop[$nodeCount]=$(grep ${nodeNames[$nodeCount]} $TEMPDIR/.kviya/work/nodesTop.out | awk '{print $3,"/", $5}')
        if [[ ${#nodeTop[$nodeCount]} -eq 0 || ${nodeTop[$nodeCount]} == '<unknown> / <unknown>' ]];then nodeTop[$nodeCount]='- / -';fi

        if [[ -z ${nodeConditions[$nodeCount]} ]]; then nodeConditions[$nodeCount]='OK';fi
        if [[ -z ${nodeLabels[$nodeCount]} ]]; then nodeLabels[$nodeCount]='-';fi
        if [[ -z ${nodeTaints[$nodeCount]} ]]; then nodeTaints[$nodeCount]='-';fi
        if [[ -z ${nodeZone[$nodeCount]} ]]; then nodeZone[$nodeCount]='-';fi
        if [[ -z ${nodeVm[$nodeCount]} ]]; then nodeVm[$nodeCount]='-';fi

        nodeCount=$[ $nodeCount + 1 ]
    done

    # Find length of each column
    nodeVarLen=(6 8 11 7 7 6 6 4)

    for VALUE in ${nodeNames[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[0]} ]; then
            nodeVarLen[0]=$[ ${#VALUE} + 2 ]
        fi
    done

    readynodes=0
    for VALUE in ${nodeStatuses[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[1]} ]; then
            nodeVarLen[1]=$[ ${#VALUE} + 2 ]
        fi
        if [ $VALUE == 'Ready' ]; then readynodes=$[ $readynodes + 1 ]; fi
    done
    for VALUE in ${nodeConditions[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[2]} ]; then
            nodeVarLen[2]=$[ ${#VALUE} + 2 ]
        fi
    done
    for VALUE in ${nodeLabels[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[3]} ]; then
            nodeVarLen[3]=$[ ${#VALUE} + 2 ]
        fi
    done
    for VALUE in ${nodeTaints[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[4]} ]; then
            nodeVarLen[4]=$[ ${#VALUE} + 2 ]
        fi
    done
    for VALUE in ${nodePods[@]}; do
        if [ $[ ${#VALUE} + 0 ] -gt ${nodeVarLen[5]} ]; then
            nodeVarLen[5]=$[ ${#VALUE} + 0 ]
        fi
    done
    for VALUE in ${nodeZone[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[6]} ]; then
            nodeVarLen[6]=$[ ${#VALUE} + 2 ]
        fi
    done
    for VALUE in ${nodeVm[@]}; do
        if [ $[ ${#VALUE} + 2 ] -gt ${nodeVarLen[7]} ]; then
            nodeVarLen[7]=$[ ${#VALUE} + 2 ]
        fi
    done

    echo -e "\nKubernetes Nodes ($readynodes/$nodeCount)\n" > $TEMPDIR/.kviya/work/nodeMon.out
    printf "%-${nodeVarLen[0]}s %-${nodeVarLen[1]}s %-${nodeVarLen[2]}s %-${nodeVarLen[3]}s %-${nodeVarLen[4]}s %-${nodeVarLen[7]}s %-${nodeVarLen[6]}s %${nodeVarLen[5]}s %12s %-s\n" 'NAME' 'STATUS' 'CONDITION' 'LABEL' 'TAINT' 'VM' 'ZONE' 'PODS' '  TOP (CPU / MEMORY)' '  REQUESTS (CPU / MEMORY)' >> $TEMPDIR/.kviya/work/nodeMon.out

    for (( nodeCount=0; nodeCount<${#nodeFiles[@]}; nodeCount++ )); do
        printf "%-${nodeVarLen[0]}s %-${nodeVarLen[1]}s %-${nodeVarLen[2]}s %-${nodeVarLen[3]}s %-${nodeVarLen[4]}s %-${nodeVarLen[7]}s %-${nodeVarLen[6]}s %${nodeVarLen[5]}s %10s %1s %4s %13s %4s %s %4s %8s\n" ${nodeNames[$nodeCount]} ${nodeStatuses[$nodeCount]} ${nodeConditions[$nodeCount]} ${nodeLabels[$nodeCount]} ${nodeTaints[$nodeCount]} ${nodeVm[$nodeCount]} ${nodeZone[$nodeCount]} ${nodePods[$nodeCount]} ${nodeTop[$nodeCount]} ${nodeResources[$nodeCount]} >> $TEMPDIR/.kviya/work/nodeMon.out
        
        if [ "$ARGNODEEVENTS" == 'true' ]; then
            awk '/^Events:/,0' ${nodeFiles[$nodeCount]} | awk '/-------/,0' | grep -v '\-\-\-\-\-\-\-' > $TEMPDIR/.kviya/work/${nodeNames[$nodeCount]}-events.out
            if [ -s $TEMPDIR/.kviya/work/${nodeNames[$nodeCount]}-events.out ]; then
                cat $TEMPDIR/.kviya/work/${nodeNames[$nodeCount]}-events.out >> $TEMPDIR/.kviya/work/nodeMon.out
                echo '' >> $TEMPDIR/.kviya/work/nodeMon.out
            fi
        fi
    done
    unset nodeFiles nodeNames nodeStatuses nodeTaints nodeLabels nodeConditions nodePods nodeTop nodeResources nodeZone nodeVm
    rm -f $TEMPDIR/.kviya/work/k8snode*
}
function podMon {
    ## Pod Monitoring

    # Collect initial pod list
    if [ "$ARGPLAYBACK" == 'false' ]; then 
        $KUBECTLCMD -n $ARGNAMESPACE get pod -o wide > $TEMPDIR/.kviya/work/getpod.out 2> /dev/null
    fi
    
    # Totals
    TOTAL=$(grep -v 'Completed\|NAME' -c $TEMPDIR/.kviya/work/getpod.out)

    grep -v '1/1\|2/2\|3/3\|4/4\|5/5\|6/6\|7/7\|8/8\|9/9\|Completed\|Terminating\|NAME' $TEMPDIR/.kviya/work/getpod.out | sed 's/<none> *$//' | sed 's/<none> *$//' > $TEMPDIR/.kviya/work/notready.out
    grep 'Terminating' $TEMPDIR/.kviya/work/getpod.out | sed 's/<none> *$//' | sed 's/<none> *$//' >> $TEMPDIR/.kviya/work/notready.out
    NOTREADY=$(wc -l $TEMPDIR/.kviya/work/notready.out | awk '{print $1}')

    echo -e "" > $TEMPDIR/.kviya/work/podMon.out
    echo $(echo -e "Pods ($[ $TOTAL-$NOTREADY ]/$TOTAL):";grep -v NAME $TEMPDIR/.kviya/work/getpod.out | awk '{print $3}' | sort | uniq -c | sort -nr | tr '\n' ',' | sed 's/.$//') >> $TEMPDIR/.kviya/work/podMon.out

    # Check Pods
    if [ $NOTREADY -gt 0 ] || [ $ARGREADYPODS == 'true' ] || [ ! -z "${ARGPODGREP}" ]; then
        echo '' >> $TEMPDIR/.kviya/work/podMon.out

        if [ $ARGREADYPODS == 'true' ] || [ ! -z "${ARGPODGREP}" ]; then
            grep -v 'NAME' $TEMPDIR/.kviya/work/getpod.out | grep -E "${ARGPODGREP}" | sed 's/<none> *$//' | sed 's/<none> *$//' > $TEMPDIR/.kviya/work/notready.out
        fi

        # Count pods
        PENDING=$(grep -c "Pending" $TEMPDIR/.kviya/work/notready.out)
        CONSUL=$(grep -c "sas-consul" $TEMPDIR/.kviya/work/notready.out)
        POSTGRES=$(grep -c "sas-crunchy\|sas-data-server-operator" $TEMPDIR/.kviya/work/notready.out)
        RABBIT=$(grep -c "sas-rabbitmq\|sas-arke" $TEMPDIR/.kviya/work/notready.out)
        CACHE=$(grep -c "sas-cache\|sas-redis" $TEMPDIR/.kviya/work/notready.out)
        CAS=$(grep -c "sas-cas-" $TEMPDIR/.kviya/work/notready.out)
        LOGON=$(grep -c "sas-logon-app" $TEMPDIR/.kviya/work/notready.out)
        CONFIG=$(grep -c "sas-configuration" $TEMPDIR/.kviya/work/notready.out)
        AUTH=$(grep -c "sas-authorization" $TEMPDIR/.kviya/work/notready.out)
        OTHER=$[ $NOTREADY-$PENDING-$CONSUL-$POSTGRES-$RABBIT-$CACHE-$CAS-$LOGON-$CONFIG-$AUTH ]

        head -1 $TEMPDIR/.kviya/work/getpod.out | sed 's/NOMINATED NODE//' | sed 's/READINESS GATES//' >> $TEMPDIR/.kviya/work/podMon.out
        if [ "$ARGPODEVENTS" == 'true' ]; then 
            function printPods {
                grep "$pod" $TEMPDIR/.kviya/work/notready.out >> $TEMPDIR/.kviya/work/podMon.out
                if [ $(grep -c "pod/$pod" $TEMPDIR/.kviya/work/podevents.out) -gt 0 ]; then
                    if [ "$ARGLASTPODEVENT" == 'false' ]; then
                        grep "pod/$pod" $TEMPDIR/.kviya/work/podevents.out | awk '{if ($6 ~ /kubelet/) print $1,$2,$3,$7; else print $1,$2,$3,$5'} OFS="\t" FS="[[:space:]][[:space:]]+" | sed -e 's/^/  /' >> $TEMPDIR/.kviya/work/podMon.out
                    else
                        grep "pod/$pod" $TEMPDIR/.kviya/work/podevents.out | tail -1 | awk '{if ($6 ~ /kubelet/) print $1,$2,$3,$7; else print $1,$2,$3,$5'} OFS="\t" FS="[[:space:]][[:space:]]+" | sed -e 's/^/  /' >> $TEMPDIR/.kviya/work/podMon.out
                    fi
                    echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                fi
            }
            if [ "$ARGPLAYBACK" == 'false' ]; then 
                $KUBECTLCMD get events > $TEMPDIR/.kviya/work/podevents.out 2> /dev/null
            fi
            
            if [ $PENDING -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "Pending" $TEMPDIR/.kviya/work/notready.out | awk '{print $1}'); do printPods; done
            fi
            if [ $CONSUL -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-consul" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $POSTGRES -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-crunchy\|sas-data-server-operator" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $RABBIT -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-rabbitmq\|sas-arke" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $CACHE -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-cache\|sas-redis" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $CAS -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-cas-" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $LOGON -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-logon-app" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $CONFIG -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-configuration" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $AUTH -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep "sas-authorization" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" | awk '{print $1}'); do printPods; done
            fi
            if [ $OTHER -gt 0 ] || [ $ARGREADYPODS == 'true' ] || [ ! -z "${ARGPODGREP}" ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                for pod in $(grep -v "Pending\|sas-consul\|sas-crunchy\|sas-data-server-operator\|sas-rabbitmq\|sas-cache\|sas-redis\|sas-cas-\|sas-logon-app\|sas-configuration\|sas-authorization\|sas-arke" $TEMPDIR/.kviya/work/notready.out | awk '{print $1}'); do printPods; done
            fi
        else
            if [ $PENDING -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "Pending" $TEMPDIR/.kviya/work/notready.out >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $CONSUL -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-consul" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $POSTGRES -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-crunchy\|sas-data-server-operator" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $RABBIT -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-rabbitmq\|sas-arke" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $CACHE -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-cache\|sas-redis" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $CAS -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-cas-" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $LOGON -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-logon-app" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $CONFIG -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-configuration" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $AUTH -gt 0 ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep "sas-authorization" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
            if [ $OTHER -gt 0 ] || [ $ARGREADYPODS == 'true' ] || [ ! -z "${ARGPODGREP}" ]; then
                echo -e "" >> $TEMPDIR/.kviya/work/podMon.out
                grep -v "Pending\|sas-consul\|sas-crunchy\|sas-data-server-operator\|sas-rabbitmq\|sas-cache\|sas-redis\|sas-cas-\|sas-logon-app\|sas-configuration\|sas-authorization\|sas-arke" $TEMPDIR/.kviya/work/notready.out | grep -v "Pending" >> $TEMPDIR/.kviya/work/podMon.out
            fi
        fi
    fi
}
# end kviya functions
function kviyaReport {
    # kviya variables
    ARGPLAYBACK='true'
    ARGNODEEVENTS='false'
    ARGPODEVENTS='false'
    ARGLASTPODEVENT='false'
    ARGREADYPODS='true'
    ARGPODGREP=''

    namespace=$1
    mkdir -p $TEMPDIR/.kviya/work $TEMPDIR/reports
    cp -r $TEMPDIR/kubernetes/$namespace/.kviya/$(ls $TEMPDIR/kubernetes/$namespace/.kviya | grep -Ei '[0-9]{4}D[0-9]{2}D[0-9]{2}_[0-9]{2}T[0-9]{2}T[0-9]{2}$')/* $TEMPDIR/.kviya/work
    nodeMon; podMon
    cat $TEMPDIR/.kviya/work/environmentDetails.out $TEMPDIR/.kviya/work/nodeMon.out $TEMPDIR/.kviya/work/podMon.out > $TEMPDIR/reports/kviya-report_$namespace.txt
    rm -rf "$TEMPDIR/.kviya/work"
}
function nodesTimeReport {
    mkdir -p $TEMPDIR/.get-k8s-info/nodesTimeReport

    # Check time sync between nodes
    echo -e "Nodes Time Report\n" > $TEMPDIR/reports/nodes-time-report.txt
    nodes=($($KUBECTLCMD get node -o name 2>> $logfile | cut -d '/' -f2))
    nodeTimePods=()

    # Look for pods running on each node that have the 'date' command available
    for nodeIndex in ${!nodes[@]}; do
        for pod in $($KUBECTLCMD get pod --all-namespaces -o wide 2>> $logfile | grep " Running " | grep " ${nodes[$nodeIndex]} " | awk '{print $1"/"$2}'); do
            if $timeoutCmd 10 $KUBECTLCMD -n ${pod%%/*} exec ${pod#*/} -- date -u > /dev/null 2>&1; then
                nodeTimePods[$nodeIndex]=$pod
                break
            fi
        done
    done

    # Collect date from all nodes headless
    for nodeIndex in ${!nodes[@]}; do
        nodeTimePod=${nodeTimePods[$nodeIndex]}
        if [[ ! -z $nodeTimePod ]]; then
            $KUBECTLCMD -n ${nodeTimePod%%/*} exec ${nodeTimePod#*/} -- date -u > $TEMPDIR/.get-k8s-info/nodesTimeReport/node$nodeIndex.out 2>> $logfile &
        fi
    done
    date -u > $TEMPDIR/.get-k8s-info/nodesTimeReport/jump.out 2>> $logfile &

    # Wait for results
    countWait=0
    countReady=0
    while [[ $countReady -ne ${#nodeTimePods[@]} && $countWait -le 10 ]]; do
        countReady=0
        for nodeIndex in ${!nodes[@]}; do
            if [[ -s $TEMPDIR/.get-k8s-info/nodesTimeReport/node$nodeIndex.out ]]; then
                countReady=$[ $countReady + 1 ]
            fi
        done
        countWait=$[ $countWait + 1 ]
        sleep 1
    done
    # Print report
    for nodeIndex in ${!nodes[@]}; do
        nodeDate=''
        if [[ -s $TEMPDIR/.get-k8s-info/nodesTimeReport/node$nodeIndex.out ]]; then
            nodeDate=$(cat $TEMPDIR/.get-k8s-info/nodesTimeReport/node$nodeIndex.out)
        else
            nodeDate='unavailable'
        fi
        echo -e "    - ${nodes[$nodeIndex]}\t$nodeDate" | tee -a $logfile
        echo -e "${nodes[$nodeIndex]}\t$nodeDate" >> $TEMPDIR/reports/nodes-time-report.txt
    done

    if [[ -s $TEMPDIR/.get-k8s-info/nodesTimeReport/jump.out ]]; then
        jumpDate=$(cat $TEMPDIR/.get-k8s-info/nodesTimeReport/jump.out)
    else
        jumpDate='unavailable'
    fi
    echo -e "\nJumpbox time: $jumpDate" >> $TEMPDIR/reports/nodes-time-report.txt
}
function deviceThroughputReports {
    for node in $(ls $TEMPDIR/performance/nodes); do
        # Collect device info using lsblk
        declare -A sector_size
        declare -A device_type
        declare -A parent_device
        declare -A size_map
        declare -A mount_point

        # Minimum widths based on headers
        min_dev_len=6
        min_type_len=4
        min_parent_len=6
        min_size_len=4
        min_mount_len=11

        max_dev_len=$min_dev_len
        max_type_len=$min_type_len
        max_parent_len=$min_parent_len
        max_size_len=$min_size_len
        max_mount_len=$min_mount_len

        lsblkFile="$TEMPDIR/performance/nodes/$node/commands/lsblk.txt"

        # Skip this node if the lsblk output wasn't collected
        if [[ ! -s "$lsblkFile" ]]; then continue; fi

        # Read the header line
        read -r header < "$lsblkFile"

        # Find character position of "PKNAME"
        pk_pos=$(awk -v str="PKNAME" 'BEGIN{print index("'"$header"'", str)}')

        # Print the header as-is
        echo "$header" > $TEMPDIR/.get-k8s-info/processed_lsblk.txt

        # Process the rest of the lines
        tail -n +2 "$lsblkFile" | while IFS= read -r line; do
            char="${line:$((pk_pos - 1)):1}"  # Bash uses 0-based indexing

            if [[ -z "$char" || "$char" == " " ]]; then
                # Replace the character at pk_pos with '-'
                line="${line:0:$((pk_pos - 1))}-${line:$pk_pos}"
            fi

            echo "$line" >> $TEMPDIR/.get-k8s-info/processed_lsblk.txt
        done

        while read name type sector parent size mount; do
            sector_size["$name"]=$sector
            device_type["$name"]=$type
            parent_device["$name"]=$parent
            size_map["$name"]=$size
            mount_point["$name"]=$mount

            (( ${#name} > max_dev_len )) && max_dev_len=${#name}
            (( ${#type} > max_type_len )) && max_type_len=${#type}
            (( ${#parent} > max_parent_len )) && max_parent_len=${#parent}
            (( ${#size} > max_size_len )) && max_size_len=${#size}
            (( ${#mount} > max_mount_len )) && max_mount_len=${#mount}
        done < $TEMPDIR/.get-k8s-info/processed_lsblk.txt

        # Sort device names
        sorted_devs=($(printf "%s\n" "${!sector_size[@]}" | sort))

        # Build flat maps for awk
        sector_map=""
        type_map=""
        parent_map=""
        size_map_str=""
        mount_map=""

        for dev in "${sorted_devs[@]}"; do
            sector_map+="$dev=${sector_size[$dev]} "
            type_map+="$dev=${device_type[$dev]} "
            parent_map+="$dev=${parent_device[$dev]} "
            size_map_str+="$dev=${size_map[$dev]} "
            mount_map+="$dev=${mount_point[$dev]} "
        done

        # Run awk to parse /proc/diskstats and print formatted output
        awk -v sector_map="$sector_map" \
            -v type_map="$type_map" \
            -v parent_map="$parent_map" \
            -v mount_map="$mount_map" \
            -v size_map="$size_map_str" \
            -v dev_width="$max_dev_len" \
            -v type_width="$max_type_len" \
            -v parent_width="$max_parent_len" \
            -v size_width="$max_size_len" \
            -v mount_width="$max_mount_len" '
        BEGIN {
            split(sector_map, entries, " ")
            for (i in entries) {
                split(entries[i], kv, "=")
                ss[kv[1]] = kv[2]
            }

            split(type_map, entries, " ")
            for (i in entries) {
                split(entries[i], kv, "=")
                dt[kv[1]] = kv[2]
            }

            split(parent_map, entries, " ")
            for (i in entries) {
                split(entries[i], kv, "=")
                pd[kv[1]] = kv[2]
            }

            split(size_map, entries, " ")
            for (i in entries) {
                split(entries[i], kv, "=")
                sz[kv[1]] = kv[2]
            }

            split(mount_map, entries, " ")
            for (i in entries) {
                split(entries[i], kv, "=")
                mp[kv[1]] = kv[2]
            }

            fmt = "%-" dev_width "s %-" type_width "s %-" parent_width "s %-" size_width "s %-" mount_width "s %-12s %-12s\n"

            printf fmt, "Device", "Type", "Parent", "Size", "Mount Point", "Read MB/s", "Write MB/s"

            # Generate dynamic dashes
            dash_dev    = sprintf("%" dev_width "s", ""); gsub(/ /, "-", dash_dev)
            dash_type   = sprintf("%" type_width "s", ""); gsub(/ /, "-", dash_type)
            dash_parent = sprintf("%" parent_width "s", ""); gsub(/ /, "-", dash_parent)
            dash_size   = sprintf("%" size_width "s", ""); gsub(/ /, "-", dash_size)
            dash_mount  = sprintf("%" mount_width "s", ""); gsub(/ /, "-", dash_mount)

            printf fmt, dash_dev, dash_type, dash_parent, dash_size, dash_mount, "------------", "------------"
        }
        {
            dev=$3
            read_sectors=$6
            read_ms=$7
            write_sectors=$10
            write_ms=$11

            if (!(dev in ss)) next

            sector_size = ss[dev]
            type = dt[dev]
            parent = pd[dev]
            size = sz[dev]
            mount = mp[dev]

            read_mb = (read_sectors * sector_size) / (1024 * 1024)
            write_mb = (write_sectors * sector_size) / (1024 * 1024)

            read_throughput  = sprintf("%.2f", (read_ms > 0) ? read_mb / (read_ms / 1000) : 0)
            write_throughput = sprintf("%.2f", (write_ms > 0) ? write_mb / (write_ms / 1000) : 0)

            printf fmt, dev, type, (type == "part" ? parent : ""), size, mount, read_throughput, write_throughput
        }' < $TEMPDIR/performance/nodes/$node/proc/diskstats > $TEMPDIR/performance/nodes/$node/throughput_report.txt
    done
    rm -f $TEMPDIR/.get-k8s-info/processed_lsblk.txt
}
function performanceTasks {
    nodes=($($KUBECTLCMD get node -o name 2>> $logfile | cut -d '/' -f2))
    nodePerformancePods=()
    nodesPerformanceCommands=('getconf -a' 'top -bn 1 -w 512 | head -5' 'free -h' lscpu 'lsblk -l -o NAME,TYPE,LOG-SEC,PKNAME,SIZE,MOUNTPOINT' lsipc)
    nodesPerformanceFiles=('/proc/cpuinfo' '/proc/mdstat' '/proc/meminfo' '/proc/diskstats' '/proc/cmdline' '/proc/interrupts' '/proc/partitions')

    # Look for pods running on each node that have the performance commands available
    runningPodsWide=$($KUBECTLCMD get pod --all-namespaces -o wide 2>> $logfile | grep " Running ")
    for nodeIndex in ${!nodes[@]}; do
        # Test Viya pods first
        availablePods=($(grep " ${nodes[$nodeIndex]} " <<< "$runningPodsWide" | grep ' sas-' | awk '{print $1"/"$2}'))
        availablePods+=($(grep " ${nodes[$nodeIndex]} " <<< "$runningPodsWide" | grep -v ' sas-' | awk '{print $1"/"$2}'))
        for pod in ${availablePods[@]}; do
            if $timeoutCmd 10 $KUBECTLCMD -n ${pod%%/*} exec ${pod#*/} -- type ${nodesPerformanceCommands[@]%% *} > /dev/null 2>&1; then
                nodePerformancePods[$nodeIndex]=$pod
                break
            fi
        done
    done

    # Collect performance details from the nodes
    for nodeIndex in ${!nodes[@]}; do
        nodePerformancePod=${nodePerformancePods[$nodeIndex]}
        if [[ ! -z $nodePerformancePod ]]; then
            mkdir -p $TEMPDIR/performance/nodes/${nodes[$nodeIndex]}/commands $TEMPDIR/performance/nodes/${nodes[$nodeIndex]}/proc
            for nodesPerformanceCommandIndex in ${!nodesPerformanceCommands[@]}; do
                createTask "$KUBECTLCMD -n ${nodePerformancePod%%/*} exec ${nodePerformancePod#*/} -- ${nodesPerformanceCommands[$nodesPerformanceCommandIndex]}" "$TEMPDIR/performance/nodes/${nodes[$nodeIndex]}/commands/${nodesPerformanceCommands[$nodesPerformanceCommandIndex]%% *}.txt"
            done
            for nodesPerformanceFile in ${nodesPerformanceFiles[@]}; do
                createTask "$KUBECTLCMD -n ${nodePerformancePod%%/*} exec ${nodePerformancePod#*/} -- cat ${nodesPerformanceFile}" "$TEMPDIR/performance/nodes/${nodes[$nodeIndex]}${nodesPerformanceFile}"
            done
        fi
    done
}

function captureCasLogs {
    local namespace=$1
    local casDefaultControllerPod=$2
    logFinished='false'
    mkdir -p $TEMPDIR/kubernetes/$namespace/logs
    echo "INFO: The sas-cas-server-default-controller from the $namespace namespace has recently started. Capturing logs on the background for up to 2 minutes..." | tee -a $logfile
    containerList=($($KUBECTLCMD -n $namespace get casdeployment default -o=jsonpath='{.spec.controllerTemplate.spec.initContainers[*].name} {.spec.controllerTemplate.spec.containers[*].name}' 2>> $logfile))
    podUid=$($KUBECTLCMD -n $namespace get pod $casDefaultControllerPod -o=jsonpath='{.metadata.uid}' 2>> $logfile)
    while [[ $logFinished != 'true' ]]; do
        newPodUid=$($KUBECTLCMD -n $namespace get pod $casDefaultControllerPod -o=jsonpath='{.metadata.uid}' 2>> $logfile)
        if [[ -z $newPodUid || $newPodUid != $podUid ]]; then
            echo "WARNING: The $casDefaultControllerPod pod crashed" | tee -a $logfile
            logFinished='true'
        else
            containerStatusList=($($KUBECTLCMD -n $namespace describe pod $casDefaultControllerPod 2>> $logfile | grep State | awk '{print $2}'))
            for containerIndex in ${!containerList[@]}; do
                if [[ ${containerStarted[$containerIndex]} -ne 1 && ${containerStatusList[$containerIndex]} != 'Waiting' ]]; then
                    echo "INFO: Capturing logs from the $casDefaultControllerPod:${containerList[$containerIndex]} container on the background" | tee -a $logfile
                    stdbuf -i0 -o0 -e0 $KUBECTLCMD -n $namespace logs $casDefaultControllerPod ${containerList[$containerIndex]} -f --tail=-1 > $TEMPDIR/kubernetes/$namespace/logs/${casDefaultControllerPod}_${containerList[$containerIndex]}.log 2>&1 &
                    logPid[$containerIndex]=$!
                    containerStarted[$containerIndex]=1
                fi
            done
            if [[ ! ${containerStatusList[@]} =~ 'Waiting' ]]; then
                logFinished='true'
                for pid in ${logPid[@]}; do
                    if kill -0 "$pid" 2>/dev/null; then logFinished='false'; fi
                done
            fi
            currentTime=$(date +%s)
        fi
    done
}
function waitForCas {
    echo "WARNING: The sas-cas-server-default-controller pod isn't running. Waiting on the background for it to come up..." | tee -a $logfile
    currentTime=$(date +%s)
    targetTime=$[ $currentTime + 30 ]
    namespace=$1
    casDefaultControllerPod=$2
    while [[ -z $casDefaultControllerPod && $currentTime -lt $targetTime ]]; do
        casDefaultControllerPod=$($KUBECTLCMD -n $namespace get pod -l casoperator.sas.com/node-type=controller,casoperator.sas.com/server=default --no-headers 2>> $logfile | awk '{print $1}')
        currentTime=$(date +%s)
    done
    if [[ ! -z $casDefaultControllerPod ]]; then
        currentTime=$(date +%s)
        targetTime=$[ $currentTime + 120 ]
        captureCasLogs $namespace $casDefaultControllerPod &
        captureCasLogsPid=$!
        # Wait a few seconds before checking the subprocess directory
        sleep 5
        while [[ $currentTime -lt $targetTime ]] && kill -0 "$captureCasLogsPid" 2> /dev/null; do
            sleep 1
            currentTime=$(date +%s)
        done
        jobs=$(ps -o pid= --ppid $captureCasLogsPid 2> /dev/null)
        if [[ ! -z $jobs ]] || kill -0 "$captureCasLogsPid" 2> /dev/null; then
            echo "DEBUG: Killing log collector processes that were running on the background for namespace $namespace" >> $logfile
            kill $captureCasLogsPid > /dev/null 2>&1
            wait $captureCasLogsPid 2> /dev/null
            kill $jobs > /dev/null 2>&1
        fi
    else
        echo "WARNING: The sas-cas-server-default-controller did not start" | tee -a $logfile
    fi
}
monitorGridmon() {
    local parentPid=$1
    local ns=$2
    local casPod=$3

    local gridmonPid
    local timeout=300

    # Validate input
    [[ -z "$parentPid" ]] && { echo "ERROR: monitorGridmon: missing parent PID" >> "$logfile"; return 1; }

    # Wait for gridmon.sh to appear
    while [[ -z "$gridmonPid" && $timeout -gt 0 ]]; do
        gridmonPid=$(ps -e -o pid=,ppid=,args= \
            | awk -v ppid="$parentPid" '$2 == ppid && $0 ~ /gridmon\.sh/ { print $1 }')

        timeout=$((timeout - 1))
        sleep 0.1
    done

    # If not found, exit
    [[ -z "$gridmonPid" ]] && return 1

    # Reset timeout for monitoring
    timeout=30

    echo "INFO: Gridmon capture started" >> "$logfile"
    # Wait for process to finish, or kill if it takes too long
    while kill -0 "$gridmonPid" 2>/dev/null; do
        timeout=$((timeout - 1))
        [[ $timeout -le 0 ]] && break
        sleep 1
    done

    # If still alive after timeout, kill inside container first
    if kill -0 "$gridmonPid" 2>/dev/null; then
        echo 'WARNING: The gridmon record process timed out. Aborting gridmon capture' | tee -a "$logfile"
        $timeoutCmd 10 "$KUBECTLCMD" -n "$ns" exec "$casPod" -c sas-cas-server -- bash <<'EOF' >> "$logfile" 2>&1
pid=$(pgrep -f 'gridmon\.sh.*get-k8s-info_gridmon\.out')

if [ -n "$pid" ]; then
    echo "DEBUG: Killing hung gridmon process inside container (PID $pid)"
    ps -ef | grep "$pid" | grep -v grep
    pkill -TERM -P "$pid" 2>/dev/null || true
    sleep 1
    pkill -KILL -P "$pid" 2>/dev/null || true
else
    echo "DEBUG: No gridmon process found inside container"
fi
EOF

        echo "WARNING: Killing hung $KUBECTLCMD exec process (PID $gridmonPid)" >> "$logfile"
        ps -ef | grep "$gridmonPid" | grep -v grep >> "$logfile"
        kill "$gridmonPid" 2>/dev/null
        sleep 1
        kill -9 "$gridmonPid" 2>/dev/null
    else
        echo "INFO: Gridmon capture finished successfully" >> "$logfile"
    fi
}
function captureGridmon() {
    local ns="$1"

    # Look for CASDeployments
    casDeployments=($("$KUBECTLCMD" -n "$ns" get casdeployment -o name | cut -d '/' -f2))

    for casDeployment in "${casDeployments[@]}"; do
        # Look for CAS pods
        casPods=($("$KUBECTLCMD" -n "$ns" get pod -l casoperator.sas.com/server="$casDeployment" -o name | cut -d '/' -f2))
        for casPod in "${casPods[@]}"; do
            echo "      - $casPod" | tee -a $logfile
            monitorGridmon $$ "$ns" "$casPod" &
            monitorGridmonPid=$!
            $KUBECTLCMD -n "$ns" exec -it "$casPod" -c sas-cas-server -- bash -c "timeout 10 echo 'Q' | /opt/sas/viya/home/SASFoundation/utilities/bin/gridmon.sh -record /tmp/get-k8s-info_gridmon.out" > /dev/null 2>> "$logfile"
            if [[ $? -eq 0 ]]; then
                mkdir -p "$TEMPDIR/kubernetes/$ns/exec/$casPod"
                $timeoutCmd 10 $KUBECTLCMD -n "$ns" cp "$casPod:/tmp/get-k8s-info_gridmon.out" "$TEMPDIR/kubernetes/$ns/exec/$casPod/sas-cas-server_gridmon_-record.out" -c sas-cas-server >> "$logfile" 2>&1
            fi
            $timeoutCmd 10 $KUBECTLCMD -n "$ns" exec "$casPod" -c sas-cas-server -- rm -f /tmp/get-k8s-info_gridmon.out /tmp/gridmon.hosts > /dev/null 2>> "$logfile"
            kill $monitorGridmonPid > /dev/null 2>&1
            wait $monitorGridmonPid 2> /dev/null
        done
    done
}
function createTask() {
    printf "%s\x1F%s\n" "$1" "$2" >> $TEMPDIR/.get-k8s-info/taskmanager/tasks
}
function runTask() {
    task=$1
    taskLine=$(sed "$task!d" "$TEMPDIR/.get-k8s-info/taskmanager/tasks")
    IFS=$'\x1F' read -r taskCommand taskOutput <<< "$taskLine"
    echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] [Task #$task] - Executing" >> $TEMPDIR/.get-k8s-info/workers/workers.log
    taskStart=$(date +%s)
    eval $timeoutCmd 300 ${taskCommand} > ${taskOutput} 2> $TEMPDIR/.get-k8s-info/workers/worker${worker}/syserr.log
    taskRc=$?
    taskEnd=$(date +%s)
    taskDuration=$((taskEnd - taskStart))
    taskMinutes=$((taskDuration / 60))
    if [[ ${#taskMinutes} -eq 1 ]]; then taskMinutes=0$taskMinutes; fi
    taskSeconds=$((taskDuration % 60))
    if [[ ${#taskSeconds} -eq 1 ]]; then taskSeconds=0$taskSeconds; fi
    if [[ $taskRc -eq 0 ]]; then
        echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] [Task #$task] - Finished in $taskMinutes:$taskSeconds" >> $TEMPDIR/.get-k8s-info/workers/workers.log
    else
        if [[ $taskRc -eq 124 ]]; then
            echo "The task was terminated by get-k8s-info due to a timeout (5 minutes)" >> $TEMPDIR/.get-k8s-info/workers/worker${worker}/syserr.log
            echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] [Task #$task] - Finished in $taskMinutes:$taskSeconds (Timed Out)" >> $TEMPDIR/.get-k8s-info/workers/workers.log
            echo $task >> $TEMPDIR/.get-k8s-info/workers/worker${worker}/timedOutTasks
        else
            echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] [Task #$task] - Finished in $taskMinutes:$taskSeconds (With Errors)" >> $TEMPDIR/.get-k8s-info/workers/workers.log
        fi
        echo -e "\nTask #$task: $taskCommand > ${taskOutput}" | cat - $TEMPDIR/.get-k8s-info/workers/worker${worker}/syserr.log >> $TEMPDIR/.get-k8s-info/kubectl_errors.log
    fi
    echo $task >> $TEMPDIR/.get-k8s-info/workers/worker${worker}/completedTasks
}
function taskWorker() {
    worker=$1
    taskManagerPid=$2
    echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] - Started" >> $TEMPDIR/.get-k8s-info/workers/workers.log
    currentTask=0
    lastTask=0

    mkdir $TEMPDIR/.get-k8s-info/workers/worker$worker
    touch $TEMPDIR/.get-k8s-info/workers/worker${worker}/assignedTasks
    touch $TEMPDIR/.get-k8s-info/workers/worker${worker}/completedTasks
    touch $TEMPDIR/.get-k8s-info/workers/worker${worker}/timedOutTasks
    echo $BASHPID > $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid
    
    while true; do
        currentTask=$(tail -1 $TEMPDIR/.get-k8s-info/workers/worker${worker}/assignedTasks)
        if [[ $currentTask -ne $lastTask && ! -z $currentTask ]]; then
            runTask $currentTask
            lastTask=$currentTask
        else
            sleep 0.1
        fi
        if ! kill -0 $taskManagerPid 2> /dev/null; then
            echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] - Exiting (taskmanager was terminated)" >> $TEMPDIR/.get-k8s-info/workers/workers.log
            rm -f $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid
            exit 1
        fi
    done
}
function taskManager() {
    # $BASHPID cannot be used as an argument of a background command, because it would be expanded after the fork with the pid of the child process itself
    ownPid=$BASHPID
    echo $ownPid > $TEMPDIR/.get-k8s-info/taskmanager/pid

    workers=$1
    mainPid=$2
    nextTask=1
    totalTasks=0
    endSignal=0
    workersStatus=()

    jumpBoxMetrics 'Start'
    
    # Initialize control files
    touch $TEMPDIR/.get-k8s-info/taskmanager/tasks
    echo 0 > $TEMPDIR/.get-k8s-info/taskmanager/assigned
    echo 0 > $TEMPDIR/.get-k8s-info/taskmanager/completed
    echo 0 > $TEMPDIR/.get-k8s-info/taskmanager/total

    # Initialize workers
    for worker in $(seq 1 $workers); do
        workersStatus[$worker]='running'
        taskWorker $worker $ownPid &
        while [[ ! -f "$TEMPDIR/.get-k8s-info/workers/worker$worker/pid" ]]; do
            sleep 0.1
        done
    done
    while true; do
        if [[ $endSignal -lt 2 ]]; then
            if [[ -f $TEMPDIR/.get-k8s-info/taskmanager/endsignal ]]; then endSignal=1; fi
            if [[ $endSignal -eq 0 ]]; then
                # Look for new tasks
                totalTasks=$(wc -l < $TEMPDIR/.get-k8s-info/taskmanager/tasks)
                echo $totalTasks > $TEMPDIR/.get-k8s-info/taskmanager/total
            else
                # Check for new tasks one last time
                newTotalTasks=$(wc -l < $TEMPDIR/.get-k8s-info/taskmanager/tasks)
                if [[ $newTotalTasks -eq $totalTasks ]]; then
                    endSignal=2
                else
                    totalTasks=$newTotalTasks
                    echo $totalTasks > $TEMPDIR/.get-k8s-info/taskmanager/total
                fi
            fi
        fi

        # Assign tasks to workers
        assignedTasks=0
        completedTasks=0
        for worker in $(seq 1 $workers); do
            workerAssignedTasks=$(wc -l < $TEMPDIR/.get-k8s-info/workers/worker${worker}/assignedTasks)
            workerCompletedTasks=$(wc -l < $TEMPDIR/.get-k8s-info/workers/worker${worker}/completedTasks)
            if [[ $workerAssignedTasks -eq $workerCompletedTasks && $nextTask -le $totalTasks ]]; then
                echo $nextTask >> $TEMPDIR/.get-k8s-info/workers/worker${worker}/assignedTasks
                nextTask=$[ $nextTask + 1 ]
                workerAssignedTasks=$[ $workerAssignedTasks + 1 ]
            fi
            assignedTasks=$[ $assignedTasks + $workerAssignedTasks ]
            completedTasks=$[ $completedTasks + $workerCompletedTasks ]
            if [[ $endSignal -eq 3 ]]; then
                if [[ -f $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid && $workerAssignedTasks -eq $workerCompletedTasks ]]; then
                    workerPid=$(cat $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid)
                    kill $workerPid > /dev/null 2>&1
                    rm -f $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid $TEMPDIR/.get-k8s-info/workers/worker${worker}/syserr.log
                    workersStatus[$worker]='idle'
                    echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Worker #$worker] - Exiting (killed by taskmanager)" >> $TEMPDIR/.get-k8s-info/workers/workers.log
                fi
            fi
        done
        echo $assignedTasks > $TEMPDIR/.get-k8s-info/taskmanager/assigned
        echo $completedTasks > $TEMPDIR/.get-k8s-info/taskmanager/completed
        if [[ ! ${workersStatus[@]} =~ 'running' ]]; then
            jumpBoxMetrics 'End'
            rm -f $TEMPDIR/.get-k8s-info/taskmanager/pid
            exit 0
        fi
        if [[ $endSignal -eq 2 && $assignedTasks -eq $totalTasks ]]; then
            endSignal=3
        fi
        if ! kill -0 $mainPid 2> /dev/null; then
            echo "$(date +"%Y-%m-%d %H:%M:%S:%N") [Task Manager] - Exiting (get-k8s-info is no longer running)" >> $TEMPDIR/.get-k8s-info/workers/workers.log
            rm -f $TEMPDIR/.get-k8s-info/taskmanager/pid
            exit 1
        fi
        sleep 0.1
    done
}
function getNamespaceData() {
    for namespace in $@; do
        casDefaultControllerPod=''
        isViyaNs='false'
        waitForCasPid=''

        certmanagerobjects=(certificaterequests certificates issuers)
        crunchydata4objects=(pgclusters)
        crunchydata5objects=(pgupgrades postgresclusters)
        espobjects=(espconfigs esploadbalancers esprouters espservers espupdates)
        metricsobjects=(podmetrics)
        monitoringobjects=(alertmanagerconfigs alertmanagers podmonitors probes prometheusagents prometheuses prometheusrules scrapeconfigs servicemonitors thanosrulers)
        nginxobjects=(ingresses)
        contourobjects=(httpproxies)
        openshiftobjects=(routes securitycontextconstraints)
        orchestrationobjects=(sasdeployments)
        viyaobjects=(casdeployments dataservers distributedredisclusters opendistroclusters secrets)

        getobjects=(configmaps cronjobs daemonsets deployments endpoints events horizontalpodautoscalers jobs persistentvolumeclaims poddisruptionbudgets pods podtemplates replicasets rolebindings roles secrets serviceaccounts services statefulsets)
        describeobjects=(configmaps cronjobs daemonsets deployments endpoints horizontalpodautoscalers jobs persistentvolumeclaims poddisruptionbudgets pods podtemplates replicasets rolebindings roles secrets serviceaccounts services statefulsets)
        yamlobjects=(configmaps cronjobs daemonsets deployments endpoints horizontalpodautoscalers jobs persistentvolumeclaims poddisruptionbudgets pods podtemplates replicasets rolebindings roles serviceaccounts services statefulsets)
        jsonobjects=(configmaps cronjobs daemonsets deployments endpoints events horizontalpodautoscalers jobs persistentvolumeclaims poddisruptionbudgets pods podtemplates replicasets rolebindings roles serviceaccounts services statefulsets)

        if [[ $hasMonitoringCRD == 'true' ]]; then
            getobjects+=(${monitoringobjects[@]})
            describeobjects+=(${monitoringobjects[@]})
            yamlobjects+=(${monitoringobjects[@]})
            jsonobjects+=(${monitoringobjects[@]})
        fi
        if [[ $isOpenShift == 'true' ]]; then
            getobjects+=(${openshiftobjects[@]})
            describeobjects+=(${openshiftobjects[@]})
            yamlobjects+=(${openshiftobjects[@]})
            jsonobjects+=(${openshiftobjects[@]})
        else
            if [[ $hasContour == 'true' ]]; then
                getobjects+=(${contourobjects[@]})
                describeobjects+=(${contourobjects[@]})
                yamlobjects+=(${contourobjects[@]})
                jsonobjects+=(${contourobjects[@]})
            fi
            getobjects+=(${nginxobjects[@]})
            describeobjects+=(${nginxobjects[@]})
            yamlobjects+=(${nginxobjects[@]})
            jsonobjects+=(${nginxobjects[@]})
        fi
        if [[ $hasOrchestrationCRD == 'true' ]]; then
            getobjects+=(${orchestrationobjects[@]})
            describeobjects+=(${orchestrationobjects[@]})
            yamlobjects+=(${orchestrationobjects[@]})
            jsonobjects+=(${orchestrationobjects[@]})
        fi
        if [[ $hasMetricsServer == 'true' ]]; then
            getobjects+=(${metricsobjects[@]})
            describeobjects+=(${metricsobjects[@]})
            yamlobjects+=(${metricsobjects[@]})
            jsonobjects+=(${metricsobjects[@]})
        fi
        
        if [ ! -d $TEMPDIR/kubernetes/$namespace ]; then
            echo "  - Collecting information from the '$namespace' namespace" | tee -a $logfile
            mkdir -p $TEMPDIR/kubernetes/$namespace/describe $TEMPDIR/kubernetes/$namespace/get $TEMPDIR/kubernetes/$namespace/yaml $TEMPDIR/kubernetes/$namespace/json

            # If this namespace contains a Viya deployment
            if [[ " ${viyans[*]} " =~ " ${namespace} " ]]; then
                isViyaNs='true'

                getobjects+=(${viyaobjects[@]})
                describeobjects+=(${viyaobjects[@]})
                yamlobjects+=(${viyaobjects[@]})
                jsonobjects+=(${viyaobjects[@]})

                if [[ $hasCertManagerCRD == 'true' ]]; then
                    getobjects+=(${certmanagerobjects[@]})
                    describeobjects+=(${certmanagerobjects[@]})
                    yamlobjects+=(${certmanagerobjects[@]})
                    jsonobjects+=(${certmanagerobjects[@]})
                fi
                if [[ $hasCrunchyDataCRD != 'false' ]]; then
                    if [[ $hasCrunchyDataCRD == 'v5' ]]; then
                        getobjects+=(${crunchydata5objects[@]})
                        describeobjects+=(${crunchydata5objects[@]})
                        yamlobjects+=(${crunchydata5objects[@]})
                        jsonobjects+=(${crunchydata5objects[@]})
                    else
                        getobjects+=(${crunchydata4objects[@]})
                        describeobjects+=(${crunchydata4objects[@]})
                        yamlobjects+=(${crunchydata4objects[@]})
                        jsonobjects+=(${crunchydata4objects[@]})
                    fi
                fi
                if [[ $hasEspCRD == 'true' ]]; then
                    getobjects+=(${espobjects[@]})
                    describeobjects+=(${espobjects[@]})
                    yamlobjects+=(${espobjects[@]})
                    jsonobjects+=(${espobjects[@]})
                fi

                # Check if we should wait for cas logs
                casDefaultControllerPod=$($KUBECTLCMD -n $namespace get pod -l casoperator.sas.com/node-type=controller,casoperator.sas.com/server=default --no-headers 2>> $logfile | awk '{print $1}')
                if [[ (-z $casDefaultControllerPod || $($KUBECTLCMD -n $namespace get pod $casDefaultControllerPod --no-headers 2>> $logfile | awk '{print $5}' | grep -cE '^[0-9]+s$') -gt 0) ]]; then
                    waitForCasTimeout=$[ $(date +%s) + 120 ]
                    waitForCas $namespace $casDefaultControllerPod &
                    waitForCasPid=$!
                    printf "%s\x1F%s\x1F%s\n" "$waitForCasPid" "$waitForCasTimeout" "$namespace" >> $TEMPDIR/.get-k8s-info/waitForCas
                fi

                # performance debugtag
                if [[ "$PERFORMANCE" = true ]]; then
                    echo "    - Getting pods performance information" | tee -a $logfile
                    # Collect performance information related to specific pods
                    mkdir -p $TEMPDIR/performance/pods
                    podsPerformanceCommands=('df -hT' 'top -bn 1 -w 512' 'mount' 'ps -ef' 'sysctl -a' 'ulimit -a')
                    performancePods=()
                    
                    casPods=($($KUBECTLCMD -n $namespace get pod -l app.kubernetes.io/managed-by=sas-cas-operator --no-headers 2>> $logfile | awk '{print $1}'))
                    crunchyPods=($($KUBECTLCMD -n $namespace get pod -l "postgres-operator.crunchydata.com/data=postgres" --no-headers 2>> $logfile | awk '{print $1}'))
                    rabbitmqPods=($($KUBECTLCMD -n $namespace get pod -l 'app=sas-rabbitmq-server' --no-headers 2>> $logfile | awk '{print $1}'))
                    opendistroPods=($($KUBECTLCMD -n $namespace get pod -l 'app=sas-opendistro' --no-headers 2>> $logfile | awk '{print $1}'))
                    
                    riskPods=()
                    riskPods+=($($KUBECTLCMD -n $namespace get pod -l 'app in (sas-data-mining-risk-models,sas-risk-cirrus-app,sas-risk-cirrus-builder,sas-risk-cirrus-core,sas-risk-cirrus-objects,sas-risk-data,sas-risk-modeling-app,sas-risk-modeling-core)' --no-headers 2>> $logfile | awk '{print $1}'))
                    riskPods+=($($KUBECTLCMD -n $namespace get pod -l 'app.kubernetes.io/name=sas-risk-cirrus-rcc' --no-headers 2>> $logfile | awk '{print $1}'))
                    
                    computePods=()
                    runningPods=($($KUBECTLCMD -n $namespace get pods -o=jsonpath="{.items[?(@.status.phase=='Running')].metadata.name}" 2>> $logfile))
                    podTemplates=($($KUBECTLCMD -n $namespace get podtemplates --no-headers 2>> $logfile | awk '{print $1}'))
                    for podTemplate in ${podTemplates[@]}; do
                        podtemplatePods=($($KUBECTLCMD -n $namespace get pods -o=jsonpath="{.items[?(@.metadata.annotations.launcher\.sas\.com/pod-template-name=='$podTemplate')].metadata.name}" 2>> $logfile))
                        if [[ ! -z $podtemplatePods ]]; then
                            for pod in ${podtemplatePods[@]}; do
                                if [[ " ${runningPods[@]} " =~ " $pod " ]]; then
                                    computePods+=($pod)
                                    break
                                fi
                            done
                        fi
                    done
                    
                    performancePods+=(${casPods[@]} ${crunchyPods[@]} ${computePods[@]} ${opendistroPods[@]} ${rabbitmqPods[@]} ${riskPods[@]})
                    
                    if [[ ! -z $performancePods ]]; then
                        for performancePod in ${performancePods[@]}; do
                            mkdir -p $TEMPDIR/performance/pods/$performancePod/commands
                            for podsPerformanceCommandIndex in ${!podsPerformanceCommands[@]}; do
                                createTask "$KUBECTLCMD -n $namespace exec $performancePod -- ${podsPerformanceCommands[$podsPerformanceCommandIndex]}" "$TEMPDIR/performance/pods/$performancePod/commands/${podsPerformanceCommands[$podsPerformanceCommandIndex]%% *}.txt"
                            done
                        done
                    fi
                fi
                # backups debugtag
                if [[ "$BACKUPS" = true ]]; then
                    echo "    - Getting backups information" | tee -a $logfile
                    # Information from backup PVCs
                    for backupPod in $($KUBECTLCMD -n $namespace get pod -l 'sas.com/backup-job-type in (scheduled-backup,scheduled-backup-incremental,restore,purge-backup)' --no-headers 2>> $logfile | grep ' NotReady \| Running ' | awk '{print $1}'); do
                        # sas-common-backup-data PVC
                        podContainer=$($KUBECTLCMD -n $namespace get pod $backupPod -o jsonpath={.spec.containers[0].name} 2>> $logfile)
                        if $timeoutCmd 10 $KUBECTLCMD -n $namespace exec $backupPod -c $podContainer -- df -h /sasviyabackup 2>> $logfile > /dev/null; then
                            mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$backupPod
                            createTask "$KUBECTLCMD -n $namespace exec $backupPod -c $podContainer -- find /sasviyabackup -name status.json -exec echo '{}:' \; -exec cat {} \; -exec echo -e '\n' \;" "$TEMPDIR/kubernetes/$namespace/exec/$backupPod/${podContainer}_find_status.json.txt"
                            createTask "$KUBECTLCMD -n $namespace exec $backupPod -c $podContainer -- find /sasviyabackup -name *_pg_dump.log -exec echo '{}:' \; -exec cat {} \; -exec echo -e '\n' \;" "$TEMPDIR/kubernetes/$namespace/exec/$backupPod/${podContainer}_find_pg-dump.log.txt"
                            createTask "$KUBECTLCMD -n $namespace exec $backupPod -c $podContainer -- find /sasviyabackup -name pg_restore_*.log -exec echo '{}:' \; -exec cat {} \; -exec echo -e '\n' \;" "$TEMPDIR/kubernetes/$namespace/exec/$backupPod/${podContainer}_find_pg-restore.log.txt"
                            createTask "$KUBECTLCMD -n $namespace exec $backupPod -c $podContainer -- bash -c 'ls -lRa /sasviyabackup'" "$TEMPDIR/kubernetes/$namespace/exec/$backupPod/${podContainer}_ls_sasviyabackup.txt"
                            break
                        fi
                    done
                    # sas-cas-backup-data PVC
                    if [[ ! -z $casDefaultControllerPod ]]; then
                        mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$casDefaultControllerPod
                        createTask "$KUBECTLCMD -n $namespace exec $casDefaultControllerPod -c sas-backup-agent -- bash -c 'ls -lRa /sasviyabackup'" "$TEMPDIR/kubernetes/$namespace/exec/$casDefaultControllerPod/sas-backup-agent_ls_sasviyabackups.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $casDefaultControllerPod -c sas-backup-agent -- find /sasviyabackup -name status.json -exec echo '{}:' \; -exec cat {} \; -exec echo -e '\n' \;" "$TEMPDIR/kubernetes/$namespace/exec/$casDefaultControllerPod/sas-backup-agent_find_status.json.txt"
                    fi
                    # Past backup and restore status
                    createTask "$KUBECTLCMD -n $namespace get jobs -l 'sas.com/backup-job-type in (scheduled-backup, scheduled-backup-incremental)' -L 'sas.com/sas-backup-id,sas.com/backup-job-type,sas.com/sas-backup-job-status,sas.com/sas-backup-persistence-status,sas.com/sas-backup-datasource-types,sas.com/sas-backup-include-postgres' --sort-by=.status.startTime" "$TEMPDIR/reports/backup-status_$namespace.txt"
                    createTask "$KUBECTLCMD -n $namespace get jobs -l 'sas.com/backup-job-type=restore' -L 'sas.com/sas-backup-id,sas.com/backup-job-type,sas.com/sas-restore-id,sas.com/sas-restore-status,sas.com/sas-restore-tenant-status-provider'" "$TEMPDIR/reports/restore-status_$namespace.txt"
                fi
                
                # If using Cert-Manager
                if [[ "$($KUBECTLCMD -n $namespace get $($KUBECTLCMD -n $namespace get cm -o name 2>> $logfile| grep sas-certframe-user-config | tail -1) -o=jsonpath='{.data.SAS_CERTIFICATE_GENERATOR}' 2>> $logfile)" == 'cert-manager' && "${#certmgrns[@]}" -eq 0 ]]; then 
                    echo "WARNING: cert-manager configured to be used by Viya in namespace $namespace, but a cert-manager instance wasn't found in the kubernetes cluster." | tee -a $logfile
                fi

                echo "    - Getting order number" | tee -a $logfile
                createTask "$KUBECTLCMD -n $namespace get secret -l 'orchestration.sas.com/lifecycle=image' -o jsonpath={.items[0].data.username} 2>> $logfile | base64 -d" "$TEMPDIR/versions/${namespace}_order.txt"

                echo "    - Getting cadence information" | tee -a $logfile
                createTask "$KUBECTLCMD -n $namespace get $($KUBECTLCMD get cm -n $namespace -o name 2>> $logfile | grep sas-deployment-metadata) -o jsonpath='VERSION {.data.SAS_CADENCE_DISPLAY_NAME}   RELEASE {.data.SAS_CADENCE_RELEASE}'" "$TEMPDIR/versions/${namespace}_cadence.txt"

                echo "    - Getting license information" | tee -a $logfile
                # The license is a JSON Web Token: its content (2nd part) is base64url without padding
                createTask "$KUBECTLCMD -n $namespace get $($KUBECTLCMD get secret -n $namespace -o name 2>> $logfile | grep sas-license) -o jsonpath='{.data.SAS_LICENSE}' | base64 -d 2>> $logfile | cut -d '.' -f2 | tr '_-' '/+' | awk '{ while (length(\$0) % 4) \$0 = \$0 \"=\"; print }' | base64 -d" "$TEMPDIR/versions/${namespace}_license.txt"

                # Capture ingress certificate
                echo "    - Getting ingress certificate information" | tee -a $logfile
                ingressCertificateSecrets=($($KUBECTLCMD get secret -n $namespace -o custom-columns=NAME:.metadata.name 2> /dev/null | grep '^sas-ingress-certificate-'))
                if [[ ! -z $ingressCertificateSecrets ]]; then
                    {
                    echo -e "Certificates found:\n"
                    printf '>> %s\n' "${ingressCertificateSecrets[@]}"
                    echo
                    } >> "$TEMPDIR/reports/ingress-certificates.txt"

                    for secret in "${ingressCertificateSecrets[@]}"; do
                        echo -e "\nDetails of $secret:\n" >> "$TEMPDIR"/reports/ingress-certificates.txt
                        if type openssl > /dev/null 2>&1; then
                            $KUBECTLCMD get secret -n $namespace "$secret" -o jsonpath='{.data.tls\.crt}' 2>> $logfile | base64 -d | openssl x509 -text >> "$TEMPDIR"/reports/ingress-certificates.txt
                        else
                            $KUBECTLCMD get secret -n $namespace "$secret" -o jsonpath='{.data.tls\.crt}' 2>> $logfile | base64 -d >> "$TEMPDIR"/reports/ingress-certificates.txt
                        fi
                    done
                fi

                # config debugtag
                if [[ "$CONFIG" = true ]]; then
                    echo "    - Running sas-bootstrap-config kv read" | tee -a $logfile
                    for consulPod in $($KUBECTLCMD -n $namespace get pod -l 'app=sas-consul-server' --no-headers 2>> $logfile | awk '{print $1}'); do
                        mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$consulPod
                        createTask "$KUBECTLCMD -n $namespace exec $consulPod -c sas-consul-server -- bash -c 'export CONSUL_HTTP_ADDR=\$SAS_URL_SERVICE_SCHEME://localhost:8500;consul kv get --recurse locks'" "$TEMPDIR/kubernetes/$namespace/exec/$consulPod/sas-consul-server_consul_kv_get_--recurse_locks.txt"
                        $KUBECTLCMD -n $namespace exec $consulPod -c sas-consul-server -- bash -c "export CONSUL_HTTP_ADDR=\$SAS_URL_SERVICE_SCHEME://localhost:8500;/opt/sas/viya/home/bin/sas-bootstrap-config kv read --prefix 'config/' --recurse" > $TEMPDIR/kubernetes/$namespace/exec/$consulPod/sas-consul-server_sas-bootstrap-config_kv_read.txt 2>> $logfile
                        if [ $? -eq 0 ]; then 
                            removeSensitiveData $TEMPDIR/kubernetes/$namespace/exec/$consulPod/sas-consul-server_sas-bootstrap-config_kv_read.txt
                            break
                        fi
                    done
                fi
                # postgres debugtag
                if [[ "$POSTGRES" = true && "$hasCrunchyDataCRD" != 'false' ]]; then
                    echo "    - Getting Crunchy Data PostgreSQL information" | tee -a $logfile
                    if [ $hasCrunchyDataCRD == 'v4' ]; then
                        #Crunchy4 commands
                        for pgcluster in $($KUBECTLCMD -n $namespace get pgclusters --no-headers 2>> $logfile | awk '{print $1}'); do
                            if [[ $pgcluster =~ 'crunchy' ]]; then 
                                for crunchyPod in $($KUBECTLCMD -n $namespace get pod -l "crunchy-pgha-scope=$pgcluster,role" --no-headers 2>> $logfile | awk '{print $1}'); do
                                    mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$crunchyPod
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- patronictl list" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_patronictl_list.txt"
                                done
                            fi
                        done
                    fi
                    if [ $hasCrunchyDataCRD == 'v5' ]; then
                        #Crunchy5 commands
                        for pgcluster in $($KUBECTLCMD -n $namespace get postgresclusters.postgres-operator.crunchydata.com --no-headers 2>> $logfile | awk '{print $1}'); do
                            if [[ $pgcluster =~ 'crunchy' ]]; then
                                crunchyPods=($($KUBECTLCMD -n $namespace get pod -l "postgres-operator.crunchydata.com/role=master,postgres-operator.crunchydata.com/cluster=$pgcluster" --no-headers 2>> $logfile | awk '{print $1}'))
                                if [[ -z $crunchyPods ]]; then
                                    crunchyPods=($($KUBECTLCMD -n $namespace get pod -l "postgres-operator.crunchydata.com/data=postgres,postgres-operator.crunchydata.com/cluster=$pgcluster" --no-headers 2>> $logfile | awk '{print $1}'))
                                fi
                                for crunchyPod in ${crunchyPods[@]}; do
                                    mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$crunchyPod
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- psql -d SharedServices -c 'SELECT now() - pg_stat_activity.query_start AS duration,* FROM pg_stat_activity ORDER BY duration desc;'" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_psql_running-queries.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- patronictl list" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_patronictl_list.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- patronictl history" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_patronictl_history.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- patronictl show-config" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_patronictl_show-config.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- bash -c 'cat \$PGDATA/postgresql.conf'" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_cat_postgresql.conf.txt" 
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- psql -d SharedServices -c 'SELECT n_live_tup as Estimated_Rows,* FROM pg_stat_user_tables ORDER BY n_live_tup desc;'" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_psql_table-statistics.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- psql -d SharedServices -c 'SELECT datname Database_Name, usename, application_name, COUNT(*) Count_By_Apps,version SSL_Version FROM pg_stat_activity a, pg_stat_ssl s where a.pid = s.pid GROUP BY datname,usename,application_name,version ORDER BY 1,4;'" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_psql_application-connections.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- psql -d SharedServices -c 'SELECT datname AS database_name, pg_size_pretty(pg_database_size(datname)) AS database_size FROM pg_database;'" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_psql_database-sizes.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- psql -d SharedServices -c \"SELECT nspname || '.' || relname AS relation, pg_size_pretty(pg_total_relation_size(C.oid)) AS Total_Size FROM pg_class C JOIN pg_namespace N ON N.oid = C.relnamespace WHERE relkind = 'r' AND nspname = 'pg_catalog' AND relname = 'pg_largeobject' ORDER BY pg_total_relation_size(C.oid) DESC;\"" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_psql_largeobject-table-size.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec $crunchyPod -c database -- psql -d SharedServices -c \"SELECT schemaname || '.' || relname AS relation, pg_size_pretty(pg_total_relation_size(relid)) As Total_Size, pg_size_pretty(pg_indexes_size(relid)) as Index_Size, pg_size_pretty(pg_relation_size(relid)) as Actual_Size FROM pg_catalog.pg_statio_user_tables ORDER BY pg_total_relation_size(relid) DESC;\"" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_psql_table-sizes.txt"
                                    createTask "$KUBECTLCMD -n $namespace exec -i $crunchyPod -c database -- vacuumlo -n -h ${pgcluster}-ha -U dbmsowner -v SharedServices <<< \$($KUBECTLCMD -n $namespace get secret ${pgcluster}-pguser-dbmsowner -o jsonpath={.data.password} | base64 -d)" "$TEMPDIR/kubernetes/$namespace/exec/$crunchyPod/database_vacuumlo_dry-run.txt"
                                done
                                mkdir -p $TEMPDIR/kubernetes/$namespace/exec/${pgcluster}-repo-host-0
                                createTask "$KUBECTLCMD -n $namespace exec ${pgcluster}-repo-host-0 -c pgbackrest -- pgbackrest info" "$TEMPDIR/kubernetes/$namespace/exec/${pgcluster}-repo-host-0/pgbackrest_pgbackrest_info.txt"
                                createTask "$KUBECTLCMD -n $namespace exec ${pgcluster}-repo-host-0 -c pgbackrest -- pgbackrest check --stanza=db --log-level-console=debug" "$TEMPDIR/kubernetes/$namespace/exec/${pgcluster}-repo-host-0/pgbackrest_pgbackrest_check.txt"
                            fi
                        done
                    fi
                fi
                # rabbitmq debugtag
                if [[ "$RABBITMQ" = true ]]; then
                    echo "    - Getting RabbitMQ information" | tee -a $logfile
                    for rabbitmqPod in $($KUBECTLCMD -n $namespace get pod -l 'app=sas-rabbitmq-server' --no-headers 2>> $logfile | awk '{print $1}'); do
                        mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl status'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_status.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl cluster_status'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_cluster-status.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl environment'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_environment.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_connections pid name port host peer_port peer_host ssl ssl_protocol ssl_key_exchange ssl_cipher ssl_hash peer_cert_subject peer_cert_issuer peer_cert_validity state channels protocol auth_mechanism user vhost timeout frame_max channel_max client_properties recv_oct recv_cnt send_oct send_cnt send_pend connected_at'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list_connections.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_channels pid connection name number user vhost transactional confirm consumer_count messages_unacknowledged messages_uncommitted acks_uncommitted messages_unconfirmed prefetch_count'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list_channels.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmq-diagnostics command_line_arguments'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmq-diagnostics_command-line-arguments.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmq-diagnostics os_env'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmq-diagnostics_os-env.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_queues name durable auto_delete arguments policy operator_policy effective_policy_definition pid owner_pid exclusive exclusive_consumer_pid exclusive_consumer_tag messages_ready messages_unacknowledged messages messages_ready_ram messages_unacknowledged_ram messages_ram messages_persistent message_bytes message_bytes_ready message_bytes_unacknowledged message_bytes_ram message_bytes_persistent head_message_timestamp disk_reads disk_writes consumers consumer_utilisation consumer_capacity memory state type leader members online'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-queues.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_queues messages_ready consumers name | grep -v ^0 | (sed -u 3q; sort -r -n -k 1)'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-queues-nonempty.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_exchanges name type durable auto_delete internal arguments policy'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-exchanges.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_bindings'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-bindings.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_consumers'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list_consumers.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_permissions'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-permissions.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_policies'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-policies.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_global_parameters'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-global-parameters.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_parameters'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-parameters.txt"
                        createTask "$KUBECTLCMD -n $namespace exec $rabbitmqPod -c sas-rabbitmq-server -- bash -c 'source /rabbitmq/data/.bashrc;/opt/sas/viya/home/lib/rabbitmq-server/sbin/rabbitmqctl list_unresponsive_queues'" "$TEMPDIR/kubernetes/$namespace/exec/$rabbitmqPod/sas-rabbitmq-server_rabbitmqctl_list-unresponsive-queues.txt"
                    done
                fi
                # opensearch debugtag
                if [[ "$OPENSEARCH" = true ]]; then
                    echo "    - Getting OpenSearch information" | tee -a $logfile
                    opendistroToken=$(echo -n $($KUBECTLCMD -n $namespace get secret sas-opendistro-sasadmin-secret -o jsonpath='{.data.username}' 2>> $logfile | base64 -d 2>> $logfile):$($KUBECTLCMD -n $namespace get secret sas-opendistro-sasadmin-secret -o jsonpath='{.data.password}' 2>> $logfile | base64 -d 2>> $logfile) | base64 2>> $logfile)
                    opendistroClientCm=($($KUBECTLCMD get cm -n $namespace -o custom-columns=CREATED:.metadata.creationTimestamp,NAME:.metadata.name 2>> $logfile | grep ' sas-opendistro-client-config-' | sort -k1 -t ' ' -r | awk '{print $2}'))
                    if [[ ! -z $opendistroClientCm ]]; then
                        if [[ $($KUBECTLCMD -n $namespace get cm ${opendistroClientCm[0]} -o jsonpath='{.data.OPENSEARCH_CLIENT_SSL_ENABLED} {.data.ELASTICSEARCH_CLIENT_SSL_ENABLED}' 2>> $logfile) =~ 'true' ]]; then
                            opendistroProtocol='https'
                        else
                            opendistroProtocol='http'
                        fi

                        for opendistroPod in $($KUBECTLCMD -n $namespace get pod -l 'sas.com/master-role=true' --no-headers 2>> $logfile | awk '{print $1}'); do
                            mkdir -p $TEMPDIR/kubernetes/$namespace/exec/$opendistroPod
                            createTask "$KUBECTLCMD -n $namespace exec $opendistroPod -c sas-opendistro -- curl -sk --url $opendistroProtocol://localhost:9200/_cluster/health?pretty=true --header 'Authorization: Basic $opendistroToken'" "$TEMPDIR/kubernetes/$namespace/exec/$opendistroPod/sas-opendistro_cluster_health.txt"
                            createTask "$KUBECTLCMD -n $namespace exec $opendistroPod -c sas-opendistro -- curl -sk --url $opendistroProtocol://localhost:9200/_cat/indices?s=index\&v --header 'Authorization: Basic $opendistroToken'" "$TEMPDIR/kubernetes/$namespace/exec/$opendistroPod/sas-opendistro_cat_indices.txt"
                            createTask "$KUBECTLCMD -n $namespace exec $opendistroPod -c sas-opendistro -- curl -sk --url $opendistroProtocol://localhost:9200/_cat/shards?v  --header 'Authorization: Basic $opendistroToken'" "$TEMPDIR/kubernetes/$namespace/exec/$opendistroPod/sas-opendistro_cat_shards.txt"
                        done
                    fi
                fi
            fi
            # Collect logs
            podList=$($KUBECTLCMD -n $namespace get pod --no-headers 2>> $logfile | awk '{print $1}')
            if [ ! -z "$podList" ]; then
                echo "    - kubectl logs" | tee -a $logfile
                mkdir -p $TEMPDIR/kubernetes/$namespace/logs/previous
                restartedPodList=$($KUBECTLCMD -n $namespace get pod --no-headers 2>> $logfile | awk '{if ($4 > 0) print $1}' | tr '\n' ' ')
                for pod in ${podList[@]}; do 
                    echo "      - $pod" | tee -a $logfile
                    if [[ $isViyaNs == 'false' || -z $waitForCasPid || $pod != 'sas-cas-server-default-controller' ]]; then
                        for container in $($KUBECTLCMD -n $namespace get pod $pod -o=jsonpath='{.spec.containers[*].name} {.spec.initContainers[*].name}' 2>> $logfile); do 
                            createTask "$KUBECTLCMD -n $namespace logs $pod $container" "$TEMPDIR/kubernetes/$namespace/logs/${pod}_$container.log"
                            if [[ " ${restartedPodList[@]} " =~ " $pod " ]]; then
                                createTask "$KUBECTLCMD -n $namespace logs $pod $container --previous" "$TEMPDIR/kubernetes/$namespace/logs/previous/${pod}_${container}_previous.log"
                            fi
                        done
                    else
                        echo "INFO: Logs from the sas-cas-server-default-controller pod are being collected through a background process." | tee -a $logfile
                    fi
                done
            fi

            # get objects
            echo "    - kubectl get" | tee -a $logfile
            for object in ${getobjects[@]}; do
                echo "      - $object" | tee -a $logfile
                createTask "$KUBECTLCMD -n $namespace get $object -o wide" "$TEMPDIR/kubernetes/$namespace/get/$object.txt"
            done
            # describe objects
            echo "    - kubectl describe" | tee -a $logfile
            for object in ${describeobjects[@]}; do
                echo "      - $object" | tee -a $logfile
                if [[ $object == 'sasdeployments' && $isViyaNs == 'true' ]]; then 
                    $KUBECTLCMD -n $namespace describe $object > $TEMPDIR/kubernetes/$namespace/describe/$object.txt 2>&1
                    if [[ $? -ne 0 ]]; then 
                        cat $TEMPDIR/kubernetes/$namespace/describe/$object.txt >> $logfile
                    else
                        ucPrepareCluster $namespace
                        removeSensitiveData $TEMPDIR/kubernetes/$namespace/describe/$object.txt
                    fi
                else 
                    createTask "$KUBECTLCMD -n $namespace describe $object" "$TEMPDIR/kubernetes/$namespace/describe/$object.txt"
                fi
            done
            # yaml objects
            echo "    - kubectl get -o yaml" | tee -a $logfile
            for object in ${yamlobjects[@]}; do
                echo "      - $object" | tee -a $logfile
                if [[ $object == 'sasdeployments' && $isViyaNs == 'true' ]]; then
                    $KUBECTLCMD -n $namespace get $object -o yaml > $TEMPDIR/kubernetes/$namespace/yaml/$object.yaml 2>&1
                    if [[ $? -ne 0 ]]; then 
                        cat $TEMPDIR/kubernetes/$namespace/yaml/$object.yaml >> $logfile
                        echo -n '' > $TEMPDIR/kubernetes/$namespace/yaml/$object.yaml
                    else
                        ucPrepareCluster $namespace
                        removeSensitiveData $TEMPDIR/kubernetes/$namespace/yaml/$object.yaml
                    fi
                elif [[ $object == 'secrets' ]]; then
                    viyaLicenses=($($KUBECTLCMD -n $namespace get secrets -o name 2>> $logfile | grep 'sas-viya$\|sas-cas-license\|sas-license'))
                    if [[ ${#viyaLicenses[@]} -gt 0 ]]; then
                        createTask "$KUBECTLCMD -n $namespace get ${viyaLicenses[*]} -o yaml" "$TEMPDIR/kubernetes/$namespace/yaml/$object.yaml"
                    fi
                else
                    createTask "$KUBECTLCMD -n $namespace get $object -o yaml" "$TEMPDIR/kubernetes/$namespace/yaml/$object.yaml"
                fi
            done
            # json objects
            echo "    - kubectl get -o json" | tee -a $logfile
            for object in ${jsonobjects[@]}; do
                echo "      - $object" | tee -a $logfile
                if [[ $object == 'sasdeployments' && $isViyaNs == 'true' ]]; then
                    $KUBECTLCMD -n $namespace get $object -o json > $TEMPDIR/kubernetes/$namespace/json/$object.json 2>&1
                    if [[ $? -ne 0 ]]; then 
                        cat $TEMPDIR/kubernetes/$namespace/json/$object.json >> $logfile
                        echo -n '' > $TEMPDIR/kubernetes/$namespace/json/$object.json
                    else
                        ucPrepareCluster $namespace
                        removeSensitiveData $TEMPDIR/kubernetes/$namespace/json/$object.json
                    fi
                elif [[ $object == 'secrets' ]]; then
                    viyaLicenses=($($KUBECTLCMD -n $namespace get secrets -o name 2>> $logfile | grep 'sas-viya$\|sas-cas-license\|sas-license'))
                    if [[ ${#viyaLicenses[@]} -gt 0 ]]; then
                        createTask "$KUBECTLCMD -n $namespace get ${viyaLicenses[*]} -o json" "$TEMPDIR/kubernetes/$namespace/json/$object.json"
                    fi
                else
                    createTask "$KUBECTLCMD -n $namespace get $object -o json" "$TEMPDIR/kubernetes/$namespace/json/$object.json"
                fi
            done
            # kubectl top pods
            echo "    - kubectl top pod" | tee -a $logfile
            mkdir -p $TEMPDIR/kubernetes/$namespace/top
            if [[ $KUBECTLCMD == 'kubectl' ]]; then
                createTask "$KUBECTLCMD -n $namespace top pod" "$TEMPDIR/kubernetes/$namespace/top/pods.txt"
            else
                createTask "$KUBECTLCMD -n $namespace adm top pod" "$TEMPDIR/kubernetes/$namespace/top/pods.txt"
            fi
            unset podList

            # Capture gridmon from CAS nodes
            if  [[ $isViyaNs == 'true' ]]; then
                echo "    - Capturing gridmon from CAS pods" | tee -a $logfile
                captureGridmon $namespace
            fi
        fi
    done
}
function generateKviyaReport() {
    namespace=$1
    # Collect 'kviya' compatible playback file
    saveTime=$(date +"%YD%mD%d_%HT%MT%S")
    mkdir -p $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime
    cp $TEMPDIR/kubernetes/clusterwide/get/nodes.txt $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/getnodes.out 2>> $logfile
    cp $TEMPDIR/kubernetes/clusterwide/describe/nodes.txt $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/nodes-describe.out 2>> $logfile
    cp $TEMPDIR/kubernetes/$namespace/get/pods.txt $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/getpod.out 2>> $logfile
    cp $TEMPDIR/kubernetes/$namespace/get/events.txt $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/podevents.out 2>> $logfile
    cp $TEMPDIR/kubernetes/clusterwide/top/nodes.txt $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/nodesTop.out 2>> $logfile
    cp $TEMPDIR/kubernetes/$namespace/top/pods.txt $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/podsTop.out 2>> $logfile
    if [[ " ${viyans[@]} " =~ " $namespace " ]]; then
        # Capture environment details (dozens of kubectl commands, one after the other)
        echo "  - Generating the environment details report of the '$namespace' namespace" | tee -a $logfile
        mkdir -p "$TEMPDIR/.get-k8s-info/environment" "$TEMPDIR/reports/json"
        environmentDetails $namespace "$TEMPDIR/.get-k8s-info/environment/$namespace.tsv" > $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/environmentDetails.out
        environmentJson "$namespace" "$TEMPDIR/.get-k8s-info/environment/$namespace.tsv" > "$TEMPDIR/reports/json/environment-details_$namespace.json" 2>> "$logfile"
        ucUtf8 "$TEMPDIR/reports/json/environment-details_$namespace.json"
        if [[ ! -f $TEMPDIR/.get-k8s-info/sendToCase.out ]]; then
            cp $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/environmentDetails.out $TEMPDIR/.get-k8s-info/sendToCase.out
        else
            sed -n '/^Viya Environment$/,$p' $TEMPDIR/kubernetes/$namespace/.kviya/$saveTime/environmentDetails.out >> $TEMPDIR/.get-k8s-info/sendToCase.out
        fi
        # Generate kviya report
        echo "DEBUG: Generating kviya report for namespace $namespace" >> $logfile
        kviyaReport $namespace
    fi
    tar -czf "$TEMPDIR/kubernetes/$namespace/.kviya/$saveTime.tgz" --directory="$TEMPDIR/kubernetes/$namespace/.kviya" $saveTime 2>> $logfile
    rm -rf "$TEMPDIR/kubernetes/$namespace/.kviya/$saveTime" 2>> $logfile
}
function showProgress {
    percent=$[ 100 * $completedTasks / $totalTasks ]
    done=$[ 40 * $percent / 100 ]
    todo=$[ 40 - $done ]

    done_sub_bar=$(printf "%${done}s" | tr " " "#")
    todo_sub_bar=$(printf "%${todo}s" | tr " " "-")

    echo -ne "Progress: ${loading[$loadingIndex]} [$done_sub_bar$todo_sub_bar] $percent% ($completedTasks/$totalTasks) Tasks Completed"
}
function waitForTasks {
    touch $TEMPDIR/.get-k8s-info/taskmanager/endsignal

    loading=('/' '-' '\' '|')
    loadingIndex=0

    completedTasks=0
    totalTasks=0

    seperator='---------------------------------------------------------------------------------------------------'
    rows="%6s  %5s  %7s    %s\n"

    echo -e '\nWaiting for tasks to finish:\n'
    for n in $(seq -3 $WORKERS); do
        echo;
    done
    while [[ $completedTasks -lt $totalTasks || $totalTasks -eq 0 ]]; do
        newCompletedTasks=$(cat $TEMPDIR/.get-k8s-info/taskmanager/completed)
        if [[ ! -z $newCompletedTasks ]]; then
            newTotalTasks=$(wc -l < $TEMPDIR/.get-k8s-info/taskmanager/tasks 2>> $logfile)
            if [[ ! -z $newTotalTasks ]]; then
                completedTasks=$newCompletedTasks
                totalTasks=$newTotalTasks
            fi
        fi

        if kill -0 $taskManagerPid 2> /dev/null; then
            tput cup $[ $(tput lines) - $WORKERS - 5 ] 0
            showProgress
            printf "\n\n$rows" Worker Task Time Command
            printf "%.$(tput cols)s\n" "$seperator"
            
            for worker in $(seq 1 $WORKERS); do
                workerStatus[${worker}0]=$(tail -1 $TEMPDIR/.get-k8s-info/workers/worker${worker}/assignedTasks)
                completedTask=$(tail -1 $TEMPDIR/.get-k8s-info/workers/worker${worker}/completedTasks)
                if [[ $completedTask -ne ${workerStatus[${worker}0]} ]]; then
                    taskStart=$(date -r $TEMPDIR/.get-k8s-info/workers/worker${worker}/assignedTasks +%s)
                    workerStatus[${worker}1]=$(date -ud "@$[ $(date +%s) - $taskStart ]" +%M:%S)
                    workerTaskLine=$(sed "${workerStatus[${worker}0]}!d" $TEMPDIR/.get-k8s-info/taskmanager/tasks)
                    IFS=$'\x1F' read -r workerTaskCommand workerTaskOutput <<< $workerTaskLine
                    workerStatus[${worker}2]="$workerTaskCommand"
                    if [[ ${#workerStatus[${worker}2]} -gt 100 ]]; then
                        workerStatus[${worker}2]="${workerStatus[${worker}2]::100} ..."
                    fi
                else
                    if [[ ! -f $TEMPDIR/.get-k8s-info/workers/worker${worker}/pid ]]; then
                        workerStatus[${worker}2]='Finished'
                    fi
                fi
                if [[ ${workerStatus[${worker}0]} != ${lastWorkerStatus[${worker}0]} ||
                      ${workerStatus[${worker}1]} != ${lastWorkerStatus[${worker}1]} ||
                      ${workerStatus[${worker}2]} != ${lastWorkerStatus[${worker}2]} ]]; then
                    tput cup $[ $(tput lines) - $WORKERS + $worker -2 ] 0
                    tput el
                    if [[ ${workerStatus[${worker}2]} == 'Finished' ]]; then
                        printf "$rows" "$worker" " " " " "${workerStatus[${worker}2]}"
                    else
                        printf "$rows" "$worker" "${workerStatus[${worker}0]}" "${workerStatus[${worker}1]}" "${workerStatus[${worker}2]}"
                    fi
                fi
                lastWorkerStatus[${worker}0]=${workerStatus[${worker}0]}
                lastWorkerStatus[${worker}1]=${workerStatus[${worker}1]}
                lastWorkerStatus[${worker}2]=${workerStatus[${worker}2]}
            done
        else
            completedTasks=$(cat $TEMPDIR/.get-k8s-info/taskmanager/completed)
            break
        fi
        if [[ $loadingIndex -eq 3 ]]; then loadingIndex=0; else loadingIndex=$[ $loadingIndex + 1 ]; fi
        sleep 0.1s
    done
    # The cursor can be in any row of the workers table: draw it again from the progress line, with all the workers finished
    tput cup $[ $(tput lines) - $WORKERS - 5 ] 0
    showProgress
    tput ed
    if [[ $completedTasks -lt $totalTasks ]]; then
        echo -e "\n\nERROR: The taskmanager process stopped unexpectedly with only $completedTasks out of $totalTasks tasks completed. Some information may be missing from the output." | tee -a $logfile
        rm -f $TEMPDIR/.get-k8s-info/taskmanager/pid
        echo
    else
        printf "\n\n$rows" Worker Task Time Command
        printf "%.$(tput cols)s\n" "$seperator"
        for worker in $(seq 1 $WORKERS); do printf "$rows" "$worker" ' ' ' ' 'Finished'; done
    fi
    # Remove sensitive data from get-k8s-info files
    removeSensitiveData $TEMPDIR/.get-k8s-info/kubectl_errors.log > /dev/null
    removeSensitiveData $TEMPDIR/.get-k8s-info/taskmanager/tasks > /dev/null
    # Remove service account tokens from 'kubectl describe secrets' outputs
    for secretsFile in $TEMPDIR/kubernetes/*/describe/secrets.txt; do
        if [[ -f $secretsFile ]]; then removeSensitiveData $secretsFile > /dev/null; fi
    done

    for worker in $(seq 1 $WORKERS); do
        timedOutTasks+=($(cat $TEMPDIR/.get-k8s-info/workers/worker${worker}/timedOutTasks))
    done
    if [[ ${#timedOutTasks[@]} -gt 0 ]]; then
        IFS=$'\n' timedOutTasks=($(sort -n <<<"${timedOutTasks[*]}"))
        unset IFS
        echo -e '\nWARNING: The following tasks were terminated by get-k8s-info due to a timeout (5 minutes):' | tee -a $logfile
        printf "\n%5s    %s\n" Task Command | tee -a $logfile
        echo $seperator | tee -a $logfile
        for task in ${timedOutTasks[@]}; do
            timedOutTaskLine=$(sed "$task!d" $TEMPDIR/.get-k8s-info/taskmanager/tasks)
            IFS=$'\x1F' read -r taskCommand taskOutput <<< $timedOutTaskLine
            if [[ ${#taskCommand} -gt 100 ]]; then
                taskCommand="${taskCommand::100} ..."
            fi
            printf "%5s    %s\n" "${task}" "${taskCommand}" | tee -a $logfile
        done
    fi

    if [[ -f $TEMPDIR/.get-k8s-info/waitForCas ]]; then
        while IFS=$'\x1F' read -r waitForCasPid waitForCasTimeout waitForCasNamespace; do
            currentTime=$[ $(date +%s) - 30 ]
            if [[ $currentTime -lt $waitForCasTimeout ]]; then
                echo -e "\nINFO: Waiting $[ $waitForCasTimeout - $currentTime ] seconds for background processes from namespace $waitForCasNamespace to finish"
                sleep $[ $waitForCasTimeout - $currentTime ]
            fi
            captureCasLogsPid=$(ps -o pid= --ppid "$waitForCasPid")
            if [[ ! -z $captureCasLogsPid ]] && kill -0 "$captureCasLogsPid" 2> /dev/null; then
                jobs=$(ps -o pid= --ppid "$captureCasLogsPid")
                kill $captureCasLogsPid > /dev/null 2>&1
                wait $captureCasLogsPid 2> /dev/null
                kill $jobs > /dev/null 2>&1
            fi
            kill $waitForCasPid > /dev/null 2>&1
            wait $waitForCasPid 2> /dev/null
        done < "$TEMPDIR/.get-k8s-info/waitForCas"
    fi
}
function jumpBoxMetrics () {
    # Collect key system metrics from the jumpbox VM to evaluate script performance and system load
    echo '-------------------------------------------------------------------------------' >> $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt
    echo "$1 time: $(date)" >> $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt
    echo '-------------------------------------------------------------------------------' >> $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt
    top -bn 1 -w 512 | awk 'NF==0 {exit} 1' >> $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt
    echo -e '\n' >> $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt
}
# Deployment assets: collected, checked and redacted by a background job (started after the task manager) while the
# cluster information is collected. Its messages go to the log only.
function collectDeploymentAssets {
    echo "  - Collecting deployment assets" >> $logfile
    mkdir $TEMPDIR/assets 2>> $logfile
    cd $DEPLOYPATH 2>> $logfile
    # Files to collect: see isCollectedAssetPath
    find . \( -path "*/.get-k8s-info.tmp.*" -o -path "*sas-bases*" \) -prune -o ! -type d -printf '%y\t%p\n' 2>> $logfile | \
        while IFS=$'\t' read -r assetType assetPath; do
            if isCollectedAssetPath "$assetPath" "$assetType"; then printf '%s\n' "$assetPath"; fi
        done | tar -cf "$TEMPDIR/assets/assets.tar" --no-recursion -T - 2>> $logfile
    tar xf "$TEMPDIR/assets/assets.tar" --directory "$TEMPDIR/assets" 2>> $logfile
    rm -rf "$TEMPDIR/assets/assets.tar" 2>> $logfile
    # tar keeps the permissions from $deploy: the copies must be writable to be redacted (and removed at the end)
    chmod -R u+w "$TEMPDIR/assets" 2>> $logfile
    # SASDeployment files: extract, check and redact the files of their userContent (before the assets are redacted)
    ucPrepareAssets
    assetFiles=()
    while IFS= read -r -d '' assetPath; do assetFiles+=("$assetPath"); done < <(find "$TEMPDIR/assets" -type f -print0 2>> $logfile)
    removeSensitiveData "${assetFiles[@]}"
    # Restore the original modification time of the collected files and directories
    find "$TEMPDIR/assets" -mindepth 1 -depth ! -type l 2>> $logfile | while IFS= read -r assetPath; do
        touch -r "./${assetPath#$TEMPDIR/assets/}" "$assetPath" 2>> $logfile
    done
    if [[ -d ./sas-bases ]]; then
        cp -Rp ./sas-bases $TEMPDIR/assets/sas-bases 2>> $logfile
    fi
    # Listing of all files from the $deploy directory, with their original modification time, permissions, owner and size
    {
        echo -e "Listing of the \$deploy directory: $displayDeployPath\n"
        {
            printf 'Modified\tPermissions\tOwner\tSize\tPath\n'
            find . -path "*/.get-k8s-info.tmp.*" -prune -o \( -type l -printf '%TY-%Tm-%Td %TH:%TM:%TS %Tz\t%M\t%u:%g\t%s\t%p -> %l\n' \) \
                -o -printf '%TY-%Tm-%Td %TH:%TM:%TS %Tz\t%M\t%u:%g\t%s\t%p\n' 2>> $logfile | LC_ALL=C sort -t $'\t' -k5
        } | awk -F '\t' '
            # Drop the fraction of seconds and align the columns
            { sub(/\.[0-9]+ /, " ", $1); n = NR; for (i = 1; i <= 5; i++) { col[NR, i] = $i; if (i < 5 && length($i) > w[i]) w[i] = length($i) } }
            END { for (r = 1; r <= n; r++) printf "%-" w[1] "s  %-" w[2] "s  %-" w[3] "s  %" w[4] "s  %s\n", col[r, 1], col[r, 2], col[r, 3], col[r, 4], col[r, 5] }'
    } > $TEMPDIR/reports/deployment-assets-listing.txt
}
# --- Temporary folder and its disk ---
# The collected data (pod logs can be large) stays uncompressed in the temporary folder until the output file is created
tempMinKB=20480        # the disk is considered full below this
tempWarnKB=1048576     # warning at the start below this
# Free space (KB) of the disk of a folder, empty when unknown
function freeSpace {
    $timeoutCmd 10 df -Pk "$1" 2> /dev/null | awk 'NR > 1 && sub(/ +([0-9]+%|-) .*$/, "") { print $NF; exit }'
}
function sizeText {
    awk -v k="$1" 'BEGIN { if (k >= 1048576) printf "%.1f GB", k / 1048576; else printf "%d MB", k / 1024 }'
}
# Sets TEMPDIR: in $TMPDIR when it is set, else in /tmp or in the output path (never inside $deploy), the one with more
# free space. The others are used when it can't be created there.
function createTempDir {
    local dirs=(/tmp "$OUTPATH") dir tmpFree outFree
    tmpFree=$(freeSpace /tmp); outFree=$(freeSpace "$OUTPATH")
    echo "DEBUG: Free space (KB): /tmp ${tmpFree:-unknown}, output path ${outFree:-unknown}" >> "$logfile"
    if [[ ${outFree:-0} -gt ${tmpFree:-0} ]]; then dirs=("$OUTPATH" /tmp); fi
    TEMPDIR=''
    for dir in ${TMPDIR:+"$TMPDIR"} "${dirs[@]}"; do
        TEMPDIR=$(mktemp -d --tmpdir="$dir" .get-k8s-info.tmp.XXXXXXXXXX 2> /dev/null)
        if [[ -n "$TEMPDIR" ]]; then break; fi
    done
    [[ -n "$TEMPDIR" ]]
}
# Temporary folders of runs that were killed: listed, never deleted. They go to the log at the start, and to the screen
# when the script finishes (showOldTempDirs): the progress screen would hide them
oldTempDirs=(); oldTempSizes=()
function findOldTempDirs {
    local dir old pid i
    while IFS= read -r dir; do
        if [[ "$dir" == "$TEMPDIR" ]]; then continue; fi
        # In use by another run (or just created by it)
        pid=$(cat "$dir/.get-k8s-info/pid" 2> /dev/null)
        if [[ -n "$pid" ]]; then if kill -0 "$pid" 2> /dev/null; then continue; fi
        elif [[ -z "$(find "$dir" -maxdepth 0 -mmin +10 2> /dev/null)" ]]; then continue; fi
        old=$($timeoutCmd 10 du -sk "$dir" 2> /dev/null | awk '{ print $1 }')
        oldTempDirs+=("$dir"); oldTempSizes+=("$( [[ -n "$old" ]] && sizeText "$old" || echo 'size unknown')")
    done < <(for dir in "${TMPDIR:-/tmp}" /tmp "$OUTPATH"; do realpath "$dir" 2> /dev/null; done | sort -u | while IFS= read -r dir; do
        find "$dir" -maxdepth 1 -type d -user "$(id -u)" -name '.get-k8s-info.tmp.*' 2> /dev/null; done | sort -u)
    for i in "${!oldTempDirs[@]}"; do echo "INFO: Temporary folder left by an earlier run: ${oldTempDirs[i]} (${oldTempSizes[i]})" >> "$logfile"; done
}
function showOldTempDirs {
    local i list=''
    for i in "${!oldTempDirs[@]}"; do if [[ -d "${oldTempDirs[i]}" ]]; then list+="  ${oldTempDirs[i]} (${oldTempSizes[i]})"$'\n'; fi; done
    if [[ -n "$list" ]]; then
        printf '\nINFO: Temporary folders left by earlier runs. They can have sensitive data: delete them if no other get-k8s-info is running.\n%s' "$list"
    fi
}
# Background job: signals the script ($1: its pid) when the disk of the temporary folder is full
function diskWatcher {
    local free
    while kill -0 "$1" 2> /dev/null; do
        free=$(freeSpace "$TEMPDIR")
        if [[ -n "$free" && $free -lt $tempMinKB ]]; then kill -USR1 "$1"; return; fi
        sleep 1
    done
}
# The files written from now on would be missing or cut short: no output file is better than an incomplete one
function diskFull {
    trap '' USR1
    local free; free=$(freeSpace "$TEMPDIR")
    killDescendants $$ > /dev/null 2>&1
    rm -f "$outputFile"
    {
        echo -e "\n\nERROR: The disk of the temporary folder (${TEMPDIR%/*}) is full$( [[ -n "$free" ]] && echo ": $(sizeText "$free") free")."
        echo "The script was stopped because the collected files would be missing or cut short. The output file wasn't created."
        if [[ $isGkiContainer == 'true' ]]; then echo "Free some space, or use an output path in a disk with more space ('--out' option)."
        else
            echo "Free some space, or run the script again with a temporary folder in a disk with more space, outside of \$deploy:"
            echo -e "\n  TMPDIR=/path/to/folder $0 ..."
        fi
    } | tee -a "$logfile"
    showOldTempDirs
    cleanUp 1
}
tput civis
tput rmam
if ! createTempDir; then
    echo "ERROR: Unable to create a temporary directory in '${TMPDIR:-/tmp}' or '$displayOutPath'." | tee -a $logfile
    cleanUp 1
fi
tempFree=$(freeSpace "$TEMPDIR")
echo "TEMPDIR: $TEMPDIR (free space: $( [[ -n "$tempFree" ]] && sizeText "$tempFree" || echo unknown))" >> $logfile
if [[ -n "$tempFree" && $tempFree -lt $tempWarnKB ]]; then
    echo "WARNING: The temporary folder (${TEMPDIR%/*}) has only $(sizeText "$tempFree") free, which may not be enough for the pod logs. The TMPDIR variable sets another folder." | tee -a $logfile
fi
findOldTempDirs
trap diskFull USR1
diskWatcher $$ &
diskWatcherPid=$!
mkdir -p $TEMPDIR/.get-k8s-info/workers $TEMPDIR/.get-k8s-info/taskmanager $TEMPDIR/reports $TEMPDIR/versions
echo $BASHPID > $TEMPDIR/.get-k8s-info/pid

# Jump start metrics
echo "JumpBox Logical Processors: $(getconf _NPROCESSORS_ONLN 2>> $logfile)" > $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt
echo "get-k8s-info workers: $WORKERS" >> $TEMPDIR/.get-k8s-info/jumpBoxMetrics.txt

# Launch workers ($$ is used instead of $BASHPID because it is not re-expanded by the forked child process)
taskManager $WORKERS $$ &
taskManagerPid=$!

# Deployment assets in the background
assetsPid=''
if [ "$DEPLOYPATH" != 'unavailable' ]; then
    echo "  - Collecting deployment assets in the background" | tee -a $logfile
    ucInit
    collectDeploymentAssets > /dev/null 2>> $logfile &
    assetsPid=$!
    echo "$assetsPid" > $TEMPDIR/.get-k8s-info/assets.pid
fi

echo -e "\nINFO: Capturing environment information...\n" | tee -a $logfile

# Look for ingress-nginx namespaces
echo 'DEBUG: Looking for Ingress Controller namespaces' >> $logfile
ingressns=($($KUBECTLCMD get deploy -l 'app.kubernetes.io/name=ingress-nginx' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq ))
if [[ $isOpenShift == 'true' ]]; then
    ingressns+=($($KUBECTLCMD get deploy -l 'ingresscontroller.operator.openshift.io/owning-ingresscontroller' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq ))
fi
if [ ${#ingressns[@]} -gt 0 ]; then
    if [ ${#ingressns[@]} -gt 1 ]; then
        echo "WARNING: Multiple Ingress Controller instances were found in the current kubernetes cluster." | tee -a $logfile
    fi
    for INGRESS_NS in ${ingressns[@]}; do
        echo INGRESS_NS: $INGRESS_NS >> $logfile
        echo "  - Ingress controller version" | tee -a $logfile
        createTask "$KUBECTLCMD -n $INGRESS_NS get deploy -l 'app.kubernetes.io/name=ingress-nginx,app.kubernetes.io/component=controller' -o jsonpath='{.items[0].spec.template.spec.containers[].image}'" "$TEMPDIR/versions/${INGRESS_NS}_ingress-controller-version.txt"
    done
    namespaces+=(${ingressns[@]})
fi
# Look for contour namespaces
echo 'DEBUG: Looking for Contour namespaces' >> $logfile
contourns=($($KUBECTLCMD get deploy -l 'app.kubernetes.io/name=contour' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq ))
if [ ${#contourns[@]} -gt 0 ]; then
    if [ ${#contourns[@]} -gt 1 ]; then
        echo "WARNING: Multiple Contour instances were found in the current kubernetes cluster." | tee -a $logfile
    fi
    for CONTOUR_NS in ${contourns[@]}; do
        echo CONTOUR_NS: $CONTOUR_NS >> $logfile
        echo "  - Contour version" | tee -a $logfile
        createTask "$KUBECTLCMD -n $CONTOUR_NS get deploy -l 'app.kubernetes.io/name=contour' -o jsonpath='{.items[0].spec.template.spec.containers[].image}'" "$TEMPDIR/versions/${CONTOUR_NS}_contour-version.txt"
    done
    namespaces+=(${contourns[@]})
fi
# Look for cert-manager namespaces
echo 'DEBUG: Looking for cert-manager namespaces' >> $logfile
certmgrns=($($KUBECTLCMD get deploy -l 'app.kubernetes.io/name=cert-manager' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq))
if [ ${#certmgrns[@]} -gt 0 ]; then
    if [ ${#certmgrns[@]} -gt 1 ]; then
        echo "WARNING: Multiple instances of cert-manager were detected in the kubernetes cluster." | tee -a $logfile
    fi
    for CERTMGR_NS in ${certmgrns[@]}; do
        echo -e "CERTMGR_NS: $CERTMGR_NS" >> $logfile
        echo "  - cert-manager version" | tee -a $logfile
        createTask "$KUBECTLCMD -n $CERTMGR_NS get deploy -l 'app.kubernetes.io/name=cert-manager,app.kubernetes.io/component=controller' -o jsonpath='{.items[0].spec.template.spec.containers[].image}'" "$TEMPDIR/versions/${CERTMGR_NS}_cert-manager-version.txt"
    done
    namespaces+=(${certmgrns[@]})
fi
# Look for OCP cert-utils-operator namespaces
if [[ $isOpenShift == 'true' ]]; then
    echo 'DEBUG: Looking for OCP cert-utils-operator namespaces' >> $logfile
    ocpcertutilsns=($($KUBECTLCMD get deploy --all-namespaces 2>> $logfile | grep cert-utils-operator-controller-manager | awk '{print $1}' | sort | uniq))
    if [ ${#ocpcertutilsns[@]} -gt 0 ]; then
        if [ ${#ocpcertutilsns[@]} -gt 1 ]; then
            echo "WARNING: Multiple instances of OCP cert-utils-operator were detected in the kubernetes cluster." | tee -a $logfile
        fi
        for OCPCERTUTILS_NS in ${ocpcertutilsns[@]}; do
            echo -e "OCPCERTUTILS_NS: $OCPCERTUTILS_NS" >> $logfile
            echo "  - cert-utils-operator version" | tee -a $logfile
            createTask "$KUBECTLCMD -n $OCPCERTUTILS_NS get deploy cert-utils-operator-controller-manager -o jsonpath='{.spec.template.spec.containers[].image}'" "$TEMPDIR/versions/${OCPCERTUTILS_NS}_ocp-cert-utils-operator-version.txt"
        done
        namespaces+=(${ocpcertutilsns[@]})
    fi
fi
# Look for NFS External Provisioner namespaces
echo 'DEBUG: Looking for NFS External Provisioner namespaces' >> $logfile
nfsprovisionerns=($($KUBECTLCMD get deploy -l 'app=nfs-subdir-external-provisioner' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq))
if [ ${#nfsprovisionerns[@]} -gt 0 ]; then
    if [ ${#nfsprovisionerns[@]} -gt 1 ]; then
        echo "WARNING: Multiple instances of the NFS External Provisioner were detected in the kubernetes cluster." | tee -a $logfile
    fi
    for NFSPROVISIONER_NS in ${nfsprovisionerns[@]}; do
        echo -e "NFSPROVISIONER_NS: $NFSPROVISIONER_NS" >> $logfile
        echo "  - NFS External Provisioner version" | tee -a $logfile
        createTask "$KUBECTLCMD -n $NFSPROVISIONER_NS get deploy -l 'app=nfs-subdir-external-provisioner' -o jsonpath='{.items[0].spec.template.spec.containers[].image}'" "$TEMPDIR/versions/${NFSPROVISIONER_NS}_nfs-provisioner-version.txt"
    done
    namespaces+=(${nfsprovisionerns[@]})
fi
# Look for sasoperator namespaces
echo 'DEBUG: Looking for SAS Deployment Operator namespaces' >> $logfile
sasoperatorns=($($KUBECTLCMD get deploy -l 'app.kubernetes.io/name=sas-deployment-operator' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq))
if [ ${#sasoperatorns[@]} -gt 0 ]; then
    namespaces+=(${sasoperatorns[@]})
    for SASOPERATOR_NS in ${sasoperatorns[@]}; do
        echo -e "SASOPERATOR_NS: $SASOPERATOR_NS" >> $logfile
        echo "  - SAS Deployment Operator and sas-orchestration image versions" | tee -a $logfile
        # Check sasoperator mode
        if [[ $($KUBECTLCMD -n $SASOPERATOR_NS get deploy -l 'app.kubernetes.io/name=sas-deployment-operator' -o jsonpath='{.items[0].spec.template.spec.containers[].env[1].valueFrom}' 2>> $logfile) == '' ]]; then
            operatorMode='Cluster-Wide'
        else
            operatorMode='Namespace'
        fi
        echo -e "SASOPERATOR MODE: $operatorMode" >> $logfile
        createTask "$KUBECTLCMD -n $SASOPERATOR_NS get deploy -l 'app.kubernetes.io/name=sas-deployment-operator' -o jsonpath='{.items[0].spec.template.spec.containers[].image}'" "$TEMPDIR/versions/${SASOPERATOR_NS}_sas-deployment-operator-version.txt"
    done
    if type docker > /dev/null 2>&1; then
        sasOrchestrationImages > $TEMPDIR/versions/sas-orchestration-docker-image-version.txt 2>> $logfile
    fi
fi

# Look for Logging and Monitoring namespaces
echo 'DEBUG: Looking for Logging namespaces' >> $logfile
loggingns=($($KUBECTLCMD get sts -l 'app.kubernetes.io/component=v4m-search' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq))
if [[ ${#loggingns[@]} -gt 0 ]]; then 
    echo -e "LOGGING_NS: ${loggingns[@]}" >> $logfile
    namespaces+=(${loggingns[@]})
fi
echo 'DEBUG: Looking for Monitoring namespaces' >> $logfile
monitoringns=($($KUBECTLCMD get deploy -l 'app.kubernetes.io/name=grafana' --all-namespaces --no-headers 2>> $logfile | awk '{print $1}' | sort | uniq))
if [[ ${#monitoringns[@]} -gt 0 ]]; then 
    echo -e "MONITORING_NS: ${monitoringns[@]}" >> $logfile
    namespaces+=(${monitoringns[@]})
    $KUBECTLCMD -n ${monitoringns[0]} get cm v4m-metrics -o jsonpath='{.metadata.labels.app\.kubernetes\.io/version}' > $TEMPDIR/versions/${monitoringns[0]}_v4m-version.txt 2>> $logfile
fi

# get iac-dac-files
if [[ ! -z $TFVARSFILE ]]; then
    mkdir -p $TEMPDIR/iac-dac-files
    echo "  - Collecting iac information" | tee -a $logfile
    cp $TFVARSFILE $TEMPDIR/iac-dac-files/terraform.tfvars
    removeSensitiveData $TEMPDIR/iac-dac-files/terraform.tfvars
fi
if [[ ! -z $ANSIBLEVARSFILES ]]; then
    mkdir -p $TEMPDIR/iac-dac-files
    echo "  - Collecting dac information" | tee -a $logfile
    for file in ${ANSIBLEVARSFILES[@]}; do
        IFS=$'\x1F' read -r ansibleVarsFile dacns <<< "$file"
        cp "$ansibleVarsFile" "$TEMPDIR/iac-dac-files/${dacns}-ansible-vars.yaml"
        removeSensitiveData "$TEMPDIR/iac-dac-files/${dacns}-ansible-vars.yaml"
    done
fi

hasCertManagerCRD='false'
hasCrunchyDataCRD='false'
hasEspCRD='false'
hasMonitoringCRD='false'
hasOrchestrationCRD='false'
hasMetricsServer='false'
hasContour='false'

mkdir -p $TEMPDIR/kubernetes/clusterwide
mv $k8sApiResources $TEMPDIR/kubernetes/clusterwide/api-resources.txt

if grep cert-manager.io $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasCertManagerCRD='true'; fi
if grep postgres-operator.crunchydata.com $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasCrunchyDataCRD='v5'
  elif grep pgclusters.crunchydata.com $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasCrunchyDataCRD='v4'; fi
if grep iot.sas.com $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasEspCRD='true'; fi
if grep monitoring.coreos.com $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasMonitoringCRD='true'; fi
if grep orchestration.sas.com $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasOrchestrationCRD='true'; fi
if grep metrics.k8s.io $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasMetricsServer='true'; fi
if grep projectcontour.io $TEMPDIR/kubernetes/clusterwide/api-resources.txt > /dev/null 2>&1; then hasContour='true'; fi

clusterobjects=(clusterrolebindings clusterroles csidrivers customresourcedefinitions namespaces nodes persistentvolumes storageclasses)
if [[ $hasCertManagerCRD == 'true' ]]; then clusterobjects+=(clusterissuers); fi
if [[ $hasMetricsServer == 'true' ]]; then clusterobjects+=(nodemetrics); fi
if [[ $isOpenShift == 'true' ]]; then clusterobjects+=(projects); fi

echo "  - Collecting cluster wide information" | tee -a $logfile
mkdir -p $TEMPDIR/kubernetes/clusterwide/get $TEMPDIR/kubernetes/clusterwide/describe $TEMPDIR/kubernetes/clusterwide/json $TEMPDIR/kubernetes/clusterwide/yaml $TEMPDIR/kubernetes/clusterwide/top

# get cluster objects
echo "    - kubectl get" | tee -a $logfile
for object in ${clusterobjects[@]}; do
    echo "      - $object" | tee -a $logfile
    createTask "$KUBECTLCMD get $object -o wide" "$TEMPDIR/kubernetes/clusterwide/get/$object.txt"
done
# describe cluster objects
echo "    - kubectl describe" | tee -a $logfile
for object in ${clusterobjects[@]}; do
    echo "      - $object" | tee -a $logfile
    createTask "$KUBECTLCMD describe $object" "$TEMPDIR/kubernetes/clusterwide/describe/$object.txt"  
done
# get yaml cluster objects
echo "    - kubectl get -o yaml" | tee -a $logfile
for object in ${clusterobjects[@]}; do
    echo "      - $object" | tee -a $logfile
    createTask "$KUBECTLCMD get $object -o yaml" "$TEMPDIR/kubernetes/clusterwide/yaml/$object.yaml"
done
# get json cluster objects
echo "    - kubectl get -o json" | tee -a $logfile
for object in ${clusterobjects[@]}; do
    echo "      - $object" | tee -a $logfile
    createTask "$KUBECTLCMD get $object -o json" "$TEMPDIR/kubernetes/clusterwide/json/$object.json"
done
# kubectl top nodes
echo "    - kubectl top nodes" | tee -a $logfile
if [[ $KUBECTLCMD == 'kubectl' ]]; then
    createTask "$KUBECTLCMD top node" "$TEMPDIR/kubernetes/clusterwide/top/nodes.txt"
else
    createTask "$KUBECTLCMD adm top node" "$TEMPDIR/kubernetes/clusterwide/top/nodes.txt"
fi

if [[ "$PERFORMANCE" = true ]]; then
    # Capturing performance information
    echo "  - Collecting nodes performance information" | tee -a $logfile
    performanceTasks
fi

# Collect information from selected namespaces
getNamespaceData ${namespaces[@]}

echo "  - Kubernetes and Kustomize versions" | tee -a $logfile
$KUBECTLCMD version -o yaml > $TEMPDIR/versions/kubernetes.txt 2>> $logfile
cat $TEMPDIR/versions/kubernetes.txt >> $logfile
if type kustomize > /dev/null 2>&1; then
    kustomize version -o yaml > $TEMPDIR/versions/kustomize.txt 2>> $logfile
    cat $TEMPDIR/versions/kustomize.txt >> $logfile
fi

# Capturing nodes time information
echo "  - Capturing nodes time information" | tee -a $logfile
nodesTimeReport


# Wait for pending tasks
waitForTasks

# Generate kviya reports. First: the upgrade checks and the master report use the environment details
for namespace in ${namespaces[@]}; do
    if [[ ! -d $TEMPDIR/kubernetes/$namespace/.kviya ]]; then
        generateKviyaReport $namespace
    fi
done

# The cluster information collected by the tasks is compared with the deployment assets (section 7)
# Deployment assets (see collectDeploymentAssets)
if [[ -n "$assetsPid" ]]; then
    if kill -0 "$assetsPid" 2> /dev/null; then echo "  - Waiting for the deployment assets..." | tee -a $logfile; fi
    wait "$assetsPid"
    rm -f "$TEMPDIR/.get-k8s-info/assets.pid"
fi

# Checks of the deployment assets and of the SASDeployment custom resources
assetsValidationReport
# Update path and what each release on the way changes for this deployment (uses the data of the report above)
upgradeChecksReport
rm -rf "$TEMPDIR/.get-k8s-info/usercontent"

# Node Device Throughput Reports
deviceThroughputReports 2>> $logfile

# One view of the reports of the bundle (Markdown for people, JSON for tools)
masterReport
rm -rf "$TEMPDIR/.get-k8s-info/environment" "$TEMPDIR/.get-k8s-info/records"
if [[ -f $TEMPDIR/.get-k8s-info/sendToCase.out ]]; then
    echo -e "\n\nIf you have not already done so, please provide the following information to SAS Technical Support when opening or updating the Case:\n" | tee -a $logfile
    cat $TEMPDIR/.get-k8s-info/sendToCase.out | tee -a $logfile
    echo '' | tee -a $logfile
    rm $TEMPDIR/.get-k8s-info/sendToCase.out
fi
rm -rf "$TEMPDIR/.kviya" "$TEMPDIR/.get-k8s-info/usercontent" "$TEMPDIR/.get-k8s-info/redacted"

cp $logfile $TEMPDIR/.get-k8s-info/get-k8s-info.log
# Everything is collected: the output file can use the rest of the disk
kill "$diskWatcherPid" 2> /dev/null; wait "$diskWatcherPid" 2> /dev/null; diskWatcherPid=''
trap '' USR1
tempFree=$(freeSpace "$TEMPDIR")
if [[ -n "$tempFree" && $tempFree -lt $tempMinKB ]]; then diskFull; fi
tar -czf "$outputFile" --directory="$TEMPDIR" .
if [ $? -eq 0 ]; then
    outputFileDone='true'
    showOldTempDirs
    if [ $SASTSDRIVE == 'true' ]; then
        tput cnorm
        echo -e "\nDone! File '$displayOutPath/$outputFileName' was successfully created."
        # use an sftp batch file since the user password is expected from stdin
        cat > $TEMPDIR/SASTSDrive.batch <<< "put $outputFile $CASENUMBER"
        echo -e "\nINFO: Performing SASTSDrive login. Use only an email that was authorized by SAS Tech Support for the case\n"
        read -p " -> SAS Profile Email: " EMAIL
        echo ''
        sftp -oPubkeyAuthentication=no -oPasswordAuthentication=no -oNumberOfPasswordPrompts=2 -oConnectTimeout=1 -oBatchMode=no -b $TEMPDIR/SASTSDrive.batch "${EMAIL}"@sft.sas.com > /dev/null
        if [ $? -ne 0 ]; then 
            echo -e "\nERROR: Failed to send the '$displayOutPath/$outputFileName' file to SASTSDrive through sftp. Will not retry."
            echo -e "\nSend the '$displayOutPath/$outputFileName' file to SAS Tech Support using a browser (https://support.sas.com/kb/65/014.html#upload) or through the case.\n"
            cleanUp 1
        else 
            echo -e "\nFile successfully sent to SASTSDrive.\n"
            cleanUp 0
        fi
    else
        echo -e "\nDone! File '$displayOutPath/$outputFileName' was successfully created. Send it to SAS Tech Support.\n"
        cleanUp 0
    fi
else
    outFree=$(freeSpace "$OUTPATH")
    echo -e "\nERROR: Failed to save output file '$displayOutPath/$outputFileName'$( [[ -n "$outFree" ]] && echo " (free space in its disk: $(sizeText "$outFree"))")."
    # An incomplete file must not be sent
    rm -f "$outputFile"
    showOldTempDirs
    cleanUp 1
fi