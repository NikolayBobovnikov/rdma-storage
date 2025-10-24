FROM ubuntu:20.04

WORKDIR /work

# Install essentials
RUN apt update && \
    DEBIAN_FRONTEND=noninteractive apt install -y \
    wget \
    pciutils \
    tar \
    && rm -rf /var/lib/apt/lists/*

# Download MFT 4.22.1
RUN wget https://www.mellanox.com/downloads/MFT/mft-4.22.1-526-x86_64-deb.tgz -O mft.tgz

# Extract and install .deb
RUN tar -xzf mft.tgz && \
    dpkg -i mft-4.22.1-526-x86_64-deb/DEBS/mft_4.22.1-526_amd64.deb || \
    apt --fix-broken install -y

# Add MFT tools to PATH permanently
ENV PATH="/opt/mellanox/mft/bin:${PATH}"

# # Now this will work — use full path OR rely on PATH
# RUN /opt/mellanox/mft/bin/mstflint --version

CMD ["/bin/bash"]