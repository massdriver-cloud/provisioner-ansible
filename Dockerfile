ARG ANSIBLE_VERSION=14.6.0
ARG CHECKOV_VERSION=3.2.530
ARG RUN_IMG=debian:13.5-slim
ARG USER=massdriver
ARG UID=10001

FROM ${RUN_IMG} AS build
ARG ANSIBLE_VERSION
ARG CHECKOV_VERSION
# set automatically by buildx to the platform being built (amd64, arm64)
ARG TARGETARCH

# install xo, checkov
# checkov names its amd64 release X86_64 rather than amd64
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip jq python3 python3-venv && \
    rm -rf /var/lib/apt/lists/* && \
    curl -s https://api.github.com/repos/massdriver-cloud/xo/releases/latest | jq -r --arg arch "linux-${TARGETARCH}" '.assets[] | select(.name | contains($arch)) | .browser_download_url' | xargs curl -sSL -o xo.tar.gz && tar -xvf xo.tar.gz -C /tmp && mv /tmp/xo /usr/local/bin/ && rm *.tar.gz && \
    CHECKOV_ARCH=$([ "$TARGETARCH" = "amd64" ] && echo X86_64 || echo "$TARGETARCH") && \
    curl -sSL https://github.com/bridgecrewio/checkov/releases/download/${CHECKOV_VERSION}/checkov_linux_${CHECKOV_ARCH}.zip > checkov.zip && unzip checkov.zip && mv dist/checkov /usr/local/bin/ && rm *.zip

# install ansible (community package, includes the common collections) and the
# python SDKs those collections need for AWS, GCP and Kubernetes. The venv path
# must match in the final stage since venvs aren't relocatable.
RUN python3 -m venv /opt/ansible && \
    /opt/ansible/bin/pip install --no-cache-dir \
        "ansible==${ANSIBLE_VERSION}" \
        boto3 botocore \
        google-auth requests \
        kubernetes \
        jmespath netaddr passlib && \
    find /opt/ansible -name '__pycache__' -type d -prune -exec rm -rf {} +

FROM ${RUN_IMG}
ARG USER
ARG UID

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates jq git openssh-client sshpass rsync python3 && \
    rm -rf /var/lib/apt/lists/*

RUN mkdir -p -m 777 /massdriver

RUN useradd \
    --create-home \
    --shell /bin/bash \
    --uid ${UID} \
    ${USER} && \
    chown -R ${USER}:${USER} /massdriver

COPY --from=build /usr/local/bin/xo /usr/local/bin/xo
COPY --from=build /usr/local/bin/checkov /usr/local/bin/checkov
# owned by the runtime user so bundles can pip install a requirements.txt
COPY --from=build --chown=${USER}:${USER} /opt/ansible /opt/ansible
# default callback plugin path, so it loads without any ansible.cfg changes
COPY massdriver_outputs.py /usr/share/ansible/plugins/callback/massdriver_outputs.py
COPY entrypoint.sh /usr/local/bin/entrypoint.sh

USER ${USER}

ENV PATH=/opt/ansible/bin:${PATH}
ENV MASSDRIVER_PROVISIONER=ansible

WORKDIR /massdriver

ENTRYPOINT ["entrypoint.sh"]
