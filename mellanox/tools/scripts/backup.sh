#!/bin/bash

# Interactive Mellanox HCA Firmware Backup Script
# Compatible with ConnectX-3 Pro and older HCAs using flint

set -e  # Exit on any error

# Configuration
BACKUP_BASE_DIR="mellanox_backups"
LOG_FILE="backup.log"
ERROR_FILE="errors.log"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

print_status() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

print_debug() {
    echo -e "${BLUE}[DEBUG]${NC} $1"
}

print_header() {
    echo -e "${CYAN}$1${NC}"
}

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    print_error "Please run as root (use sudo)"
    exit 1
fi

# Check for required tools
check_dependencies() {
    local missing_tools=()
    
    if ! command -v lspci &> /dev/null; then
        missing_tools+=("pciutils (lspci)")
    fi
    
    if ! command -v flint &> /dev/null; then
        missing_tools+=("mft-tools (flint)")
    fi
    
    if [ ${#missing_tools[@]} -ne 0 ]; then
        print_error "Missing required tools:"
        for tool in "${missing_tools[@]}"; do
            echo "  - $tool"
        done
        echo
        echo "Please install missing tools before running this script."
        echo "For MFT tools, download from: https://www.mellanox.com/products/mft"
        echo "Note: For ConnectX-3 Pro, use MFT version 4.22.1-526 or similar older version"
        exit 1
    fi
}

# Discover all Mellanox HCAs
discover_mellanox_devices() {
    print_header "Discovering Mellanox HCAs..."
    
    # Find all Mellanox devices (vendor ID 15b3)
    local devices=()
    local device_info=()
    
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then
            devices+=("$line")
            # Extract device ID for more info
            dev_id=$(echo "$line" | awk '{print $1}')
            dev_desc=$(lspci -s "$dev_id" | cut -d: -f3- | sed 's/^[ \t]*//')
            device_info+=("$dev_id - $dev_desc")
        fi
    done < <(lspci -d 15b3: | grep -v "Virtual Function")
    
    if [ ${#devices[@]} -eq 0 ]; then
        print_error "No Mellanox HCAs found!"
        echo "Please ensure:"
        echo "1. Mellanox card is properly installed"
        echo "2. Appropriate drivers are loaded"
        echo "3. lspci shows Mellanox devices"
        exit 1
    fi
    
    # Return the arrays
    DISCOVERED_DEVICES=("${devices[@]}")
    DISCOVERED_DEVICE_INFO=("${device_info[@]}")
}

# Display devices and let user select
select_device() {
    print_header "Found ${#DISCOVERED_DEVICES[@]} Mellanox HCA(s):"
    echo
    
    for i in "${!DISCOVERED_DEVICE_INFO[@]}"; do
        echo "$((i+1)). ${DISCOVERED_DEVICE_INFO[$i]}"
    done
    
    echo
    echo "$(( ${#DISCOVERED_DEVICES[@]} + 1 )). Backup ALL devices"
    echo
    
    while true; do
        read -p "Select device to backup (1-$((${#DISCOVERED_DEVICES[@]} + 1))): " selection
        
        if [[ "$selection" =~ ^[0-9]+$ ]]; then
            if [ "$selection" -ge 1 ] && [ "$selection" -le $((${#DISCOVERED_DEVICES[@]} + 1)) ]; then
                SELECTED_INDEX=$((selection - 1))
                break
            fi
        fi
        print_error "Invalid selection. Please enter a number between 1 and $((${#DISCOVERED_DEVICES[@]} + 1))"
    done
}

# Get device ID from selection
get_selected_device() {
    if [ "$SELECTED_INDEX" -lt ${#DISCOVERED_DEVICES[@]} ]; then
        # Single device selected
        SELECTED_DEVICE=$(echo "${DISCOVERED_DEVICES[$SELECTED_INDEX]}" | awk '{print $1}')
        SELECTED_DESCRIPTION="${DISCOVERED_DEVICE_INFO[$SELECTED_INDEX]}"
        BACKUP_ALL=false
    else
        # "Backup ALL" selected
        SELECTED_DEVICE="ALL"
        SELECTED_DESCRIPTION="All Mellanox HCAs"
        BACKUP_ALL=true
    fi
}

# Get detailed information about a device
get_device_details() {
    local device="$1"
    
    print_debug "Getting details for device: $device"
    
    # Get basic info using flint query
    if sudo flint -d "$device" q 2>/dev/null > /tmp/device_query.txt; then
        DEVICE_PSID=$(grep "PSID:" /tmp/device_query.txt | head -1 | awk '{print $2}')
        DEVICE_FW_VERSION=$(grep "FW Version:" /tmp/device_query.txt | head -1 | awk '{print $3}')
        DEVICE_DESCRIPTION=$(lspci -s "$device" | cut -d: -f3- | sed 's/^[ \t]*//')
    else
        DEVICE_PSID="Unknown"
        DEVICE_FW_VERSION="Unknown"
        DEVICE_DESCRIPTION=$(lspci -s "$device" | cut -d: -f3- | sed 's/^[ \t]*//')
    fi
    
    # Clean up
    rm -f /tmp/device_query.txt
}

# Create backup directory
create_backup_dir() {
    local timestamp=$(date +%Y%m%d_%H%M%S)
    
    if [ "$BACKUP_ALL" = true ]; then
        BACKUP_DIR="$BACKUP_BASE_DIR/full_system_backup_$timestamp"
    else
        local device_simple=$(echo "$SELECTED_DEVICE" | sed 's/:/_/g')
        BACKUP_DIR="$BACKUP_BASE_DIR/${device_simple}_backup_$timestamp"
    fi
    
    mkdir -p "$BACKUP_DIR"
    
    # Store absolute paths
    ABS_BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"
    ABS_LOG_FILE="$ABS_BACKUP_DIR/$LOG_FILE"
    ABS_ERROR_FILE="$ABS_BACKUP_DIR/$ERROR_FILE"
    
    # Initialize log and error files
    touch "$ABS_LOG_FILE"
    touch "$ABS_ERROR_FILE"
}

# Run command with error handling
run_cmd() {
    local cmd="$1"
    local desc="$2"
    local output="$3"
    local device="$4"
    local current_dir="$5"
    local error_file="$6"
    
    print_status "$desc..."
    
    # Ensure error file exists
    if [ ! -f "$error_file" ]; then
        touch "$error_file" 2>/dev/null || {
            print_error "Cannot create error file: $error_file"
            return 1
        }
    fi
    
    # Change to the correct directory if specified
    if [ -n "$current_dir" ]; then
        cd "$current_dir"
    fi
    
    # Execute command and capture output
    if eval "$cmd" 2>> "$error_file"; then
        print_status "✓ $desc completed"
        return 0
    else
        print_warning "⚠ $desc failed (command may not be supported)"
        echo "Failed command: $cmd" >> "$error_file" 2>/dev/null || true
        return 1
    fi
}

# Backup single device
backup_single_device() {
    local device="$1"
    local device_simple=$(echo "$device" | sed 's/:/_/g')
    
    print_header "Backing up device: $device"
    
    # Create device-specific subdirectory for full system backup
    if [ "$BACKUP_ALL" = true ]; then
        local device_backup_dir="$ABS_BACKUP_DIR/$device_simple"
        mkdir -p "$device_backup_dir"
        cd "$device_backup_dir"
        
        # Initialize error log for this device
        touch "$ABS_ERROR_FILE"
        local device_error_file="$ABS_ERROR_FILE"
    else
        cd "$ABS_BACKUP_DIR"
        local device_error_file="$ABS_ERROR_FILE"
    fi
    
    # Get device details
    get_device_details "$device"
    
    # Create device info file
    cat > device_info.txt << EOF
Device: $device
Description: $DEVICE_DESCRIPTION
PSID: $DEVICE_PSID
FW Version: $DEVICE_FW_VERSION
Backup Date: $(date)
EOF

    # Backup operations - fixed flint commands for ConnectX-3 Pro
    # Note: For flint, the command format is: flint -d <device> <command> [options]
    run_cmd "sudo flint -d $device ri firmware.bin" "Backing up firmware binary" "firmware.bin" "$device" "$(pwd)" "$device_error_file"
    run_cmd "sudo flint -d $device dc config.ini" "Backing up firmware configuration" "config.ini" "$device" "$(pwd)" "$device_error_file"
    run_cmd "sudo flint -d $device q > query_full.txt" "Backing up full query information" "query_full.txt" "$device" "$(pwd)" "$device_error_file"
    run_cmd "sudo flint -d $device hw query > hw_query.txt" "Backing up hardware information" "hw_query.txt" "$device" "$(pwd)" "$device_error_file"
    run_cmd "sudo flint -d $device rrom rom.bin" "Backing up ROM image" "rom.bin" "$device" "$(pwd)" "$device_error_file"
    
    # Try to backup VPD using mlxburn if available
    if command -v mlxburn &> /dev/null; then
        run_cmd "sudo mlxburn -d $device -vpd > vpd.txt" "Backing up VPD information" "vpd.txt" "$device" "$(pwd)" "$device_error_file"
    else
        print_warning "mlxburn not available, skipping VPD backup"
    fi
    
    # Additional system information
    print_status "Collecting system information..."
    lspci -vvv -s "$device" > lspci_vvv.txt 2>/dev/null || true
    lspci -nn -s "$device" > lspci_nn.txt 2>/dev/null || true
    
    # Create checksums for verification - Fixed to use absolute path
    print_status "Creating checksums..."
    md5sum *.bin *.ini *.txt 2>/dev/null > checksums.md5 || true
    
    # Return to backup directory
    cd "$ABS_BACKUP_DIR"
}

# Create restore instructions
create_restore_instructions() {
    local device="$1"
    local device_simple=$(echo "$device" | sed 's/:/_/g')
    local instructions_file="RESTORE_README.txt"
    
    if [ "$BACKUP_ALL" = true ]; then
        instructions_file="$device_simple/RESTORE_README.txt"
    fi
    
    # Get device details for the instructions
    get_device_details "$device"
    
    cat > "$instructions_file" << EOF
Mellanox HCA Backup - Restore Instructions
==========================================

Device: $device
Description: $DEVICE_DESCRIPTION
PSID: $DEVICE_PSID
FW Version: $DEVICE_FW_VERSION
Backup Date: $(date)

Files in this backup:
- firmware.bin    : Full firmware binary
- config.ini      : Firmware configuration
- rom.bin         : Boot ROM image (if available)
- query_full.txt  : Card information (GUIDs, MACs, PSID, versions)
- hw_query.txt    : Hardware information
- vpd.txt         : Vital Product Data (if available)
- lspci_*.txt     : PCI device information
- device_info.txt : This device's information
- checksums.md5   : File integrity verification

Restore Commands:
1. To restore firmware: sudo flint -d $device -i firmware.bin burn
2. If PSID doesn't match: sudo flint -d $device -i firmware.bin -allow_psid_change burn
3. To restore configuration: sudo flint -d $device -i config.ini dc

Important Notes:
- Always verify the backup before flashing new firmware
- Check query_full.txt for your specific GUIDs and MAC addresses
- For ConnectX-3 cards, enable "Above 4G Decoding" in BIOS if experiencing boot issues

ConnectX-3 Pro Specific Notes:
- The GUIDs may appear as ffffffffffffffff in flint/mstflint output
- This is a known issue with ConnectX-3 Pro adapters
- The actual GUIDs are derived from the MAC addresses
- For driver/firmware purposes, the MAC-derived GUIDs are used

Emergency Recovery:
If card becomes unresponsive, you may need to use:
- Force flash: sudo flint -d $device -i firmware.bin -override_cache_replacement burn
- Or use IB bootstrapping if available

Verify checksums: md5sum -c checksums.md5
EOF
}

# Main backup function
perform_backup() {
    print_header "Starting Backup Process..."
    
    # Start MST services
    print_status "Starting MST services..."
    if command -v mst &> /dev/null; then
        mst start 2>/dev/null || true
        sleep 2
    fi
    
    create_backup_dir
    
    exec > >(tee -a "$ABS_LOG_FILE") 2>&1
    
    print_status "Backup directory: $ABS_BACKUP_DIR"
    
    if [ "$BACKUP_ALL" = true ]; then
        print_header "Backing up ALL Mellanox HCAs..."
        for device in "${DISCOVERED_DEVICES[@]}"; do
            device_id=$(echo "$device" | awk '{print $1}')
            backup_single_device "$device_id"
            create_restore_instructions "$device_id"
            echo
        done
    else
        backup_single_device "$SELECTED_DEVICE"
        create_restore_instructions "$SELECTED_DEVICE"
    fi
    
    # Final summary - Fixed to use absolute path
    print_header "Backup Completed Successfully!"
    print_status "Backup location: $ABS_BACKUP_DIR"
    echo
    print_status "Summary of backed up files:"
    find "$ABS_BACKUP_DIR" -type f -name "*.bin" -o -name "*.ini" -o -name "*.txt" | sort | while read file; do
        size=$(du -h "$file" | cut -f1)
        echo "  - $file ($size)"
    done
    
    if [ -s "$ABS_ERROR_FILE" ]; then
        echo
        print_warning "Some operations had warnings or errors. Check: $ABS_ERROR_FILE"
    fi
    
    echo
    print_warning "Important: Verify the backup files exist and have non-zero size before flashing new firmware!"
    print_status "Full log available: $ABS_LOG_FILE"
}

# Main execution flow
main() {
    print_header "Mellanox HCA Firmware Backup Tool"
    echo "This script will help you backup firmware and configuration from your Mellanox HCAs"
    echo
    
    check_dependencies
    discover_mellanox_devices
    select_device
    get_selected_device
    
    echo
    print_status "Selected: $SELECTED_DESCRIPTION"
    
    if [ "$BACKUP_ALL" = true ]; then
        echo "This will backup all ${#DISCOVERED_DEVICES[@]} Mellanox HCAs"
    else
        get_device_details "$SELECTED_DEVICE"
        echo "Device: $SELECTED_DEVICE"
        echo "Description: $DEVICE_DESCRIPTION"
        echo "PSID: $DEVICE_PSID"
        echo "FW Version: $DEVICE_FW_VERSION"
    fi
    
    echo
    read -p "Continue with backup? (y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        print_status "Backup cancelled by user"
        exit 0
    fi
    
    perform_backup
}

# Run main function
main "$@"