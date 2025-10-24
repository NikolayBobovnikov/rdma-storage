#!/bin/bash

# Interactive Mellanox HCA Firmware Flashing Script
# Compatible with ConnectX-3 Pro and older HCAs using flint

set -e  # Exit on any error

# Configuration
BACKUP_BASE_DIR="mellanox_backups"
LOG_FILE="flash.log"
ERROR_FILE="flash_errors.log"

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
    
    while true; do
        read -p "Select device to flash (1-${#DISCOVERED_DEVICES[@]}): " selection
        
        if [[ "$selection" =~ ^[0-9]+$ ]]; then
            if [ "$selection" -ge 1 ] && [ "$selection" -le ${#DISCOVERED_DEVICES[@]} ]; then
                SELECTED_INDEX=$((selection - 1))
                break
            fi
        fi
        print_error "Invalid selection. Please enter a number between 1 and ${#DISCOVERED_DEVICES[@]}"
    done
}

# Get device ID from selection
get_selected_device() {
    SELECTED_DEVICE=$(echo "${DISCOVERED_DEVICES[$SELECTED_INDEX]}" | awk '{print $1}')
    SELECTED_DESCRIPTION="${DISCOVERED_DEVICE_INFO[$SELECTED_INDEX]}"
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

# Create flash log directory
create_flash_log_dir() {
    local timestamp=$(date +%Y%m%d_%H%M%S)
    local device_simple=$(echo "$SELECTED_DEVICE" | sed 's/:/_/g')
    FLASH_LOG_DIR="$BACKUP_BASE_DIR/${device_simple}_flash_$timestamp"
    
    mkdir -p "$FLASH_LOG_DIR"
    
    # Store absolute paths
    ABS_FLASH_LOG_DIR="$(cd "$FLASH_LOG_DIR" && pwd)"
    ABS_LOG_FILE="$ABS_FLASH_LOG_DIR/$LOG_FILE"
    ABS_ERROR_FILE="$ABS_FLASH_LOG_DIR/$ERROR_FILE"
    
    # Initialize log and error files
    touch "$ABS_LOG_FILE"
    touch "$ABS_ERROR_FILE"
}

# Select firmware file
select_firmware_file() {
    print_header "Select Firmware File"
    echo
    
    # Check if any firmware files exist in current directory
    local fw_files=()
    for file in *.bin *.fw; do
        if [ -f "$file" ]; then
            fw_files+=("$file")
        fi
    done
    
    if [ ${#fw_files[@]} -gt 0 ]; then
        echo "Found firmware files in current directory:"
        for i in "${!fw_files[@]}"; do
            echo "$((i+1)). ${fw_files[$i]}"
        done
        echo "$(( ${#fw_files[@]} + 1 )). Enter custom path"
        echo
        
        while true; do
            read -p "Select firmware file (1-$((${#fw_files[@]} + 1))): " selection
            
            if [[ "$selection" =~ ^[0-9]+$ ]]; then
                if [ "$selection" -ge 1 ] && [ "$selection" -le $((${#fw_files[@]} + 1)) ]; then
                    if [ "$selection" -le ${#fw_files[@]} ]; then
                        FIRMWARE_FILE="${fw_files[$((selection - 1))]}"
                    else
                        echo
                        read -p "Enter full path to firmware file: " FIRMWARE_FILE
                        if [ ! -f "$FIRMWARE_FILE" ]; then
                            print_error "File not found: $FIRMWARE_FILE"
                            continue
                        fi
                    fi
                    break
                fi
            fi
            print_error "Invalid selection. Please enter a number between 1 and $((${#fw_files[@]} + 1))"
        done
    else
        echo "No firmware files found in current directory."
        read -p "Enter full path to firmware file: " FIRMWARE_FILE
        if [ ! -f "$FIRMWARE_FILE" ]; then
            print_error "File not found: $FIRMWARE_FILE"
            exit 1
        fi
    fi
    
    # Get firmware file info
    FIRMWARE_SIZE=$(du -h "$FIRMWARE_FILE" | cut -f1)
    print_status "Selected firmware file: $FIRMWARE_FILE ($FIRMWARE_SIZE)"
}

# Verify firmware file
verify_firmware_file() {
    print_header "Verifying Firmware File"
    
    # Check if firmware file is valid
    if ! sudo flint -i "$FIRMWARE_FILE" q 2>/dev/null > /tmp/firmware_query.txt; then
        print_error "Invalid firmware file or unable to read firmware information"
        rm -f /tmp/firmware_query.txt
        exit 1
    fi
    
    # Extract firmware info
    FW_PSID=$(grep "PSID:" /tmp/firmware_query.txt | head -1 | awk '{print $2}')
    FW_VERSION=$(grep "FW Version:" /tmp/firmware_query.txt | head -1 | awk '{print $3}')
    FW_DEVICE_ID=$(grep "Device ID:" /tmp/firmware_query.txt | head -1 | awk '{print $3}')
    
    # Clean up
    rm -f /tmp/firmware_query.txt
    
    print_status "Firmware Information:"
    echo "  PSID: $FW_PSID"
    echo "  Version: $FW_VERSION"
    echo "  Device ID: $FW_DEVICE_ID"
    echo
    
    # Check PSID compatibility
    if [ "$DEVICE_PSID" != "$FW_PSID" ]; then
        print_warning "PSID mismatch!"
        echo "  Device PSID: $DEVICE_PSID"
        echo "  Firmware PSID: $FW_PSID"
        echo
        print_warning "Flashing firmware with different PSID may require -allow_psid_change flag"
        echo
        
        while true; do
            read -p "Continue with PSID mismatch? (y/N): " confirm
            if [[ "$confirm" =~ ^[Yy]$ ]]; then
                ALLOW_PSID_CHANGE=true
                break
            elif [[ "$confirm" =~ ^[Nn]$ ]] || [ -z "$confirm" ]; then
                print_status "Flashing cancelled by user"
                exit 0
            fi
            print_error "Please enter y or n"
        done
    else
        ALLOW_PSID_CHANGE=false
    fi
}

# Create backup before flashing
create_backup() {
    print_header "Creating Backup Before Flashing"
    
    local timestamp=$(date +%Y%m%d_%H%M%S)
    local device_simple=$(echo "$SELECTED_DEVICE" | sed 's/:/_/g')
    local backup_dir="$ABS_FLASH_LOG_DIR/${device_simple}_pre_flash_backup_$timestamp"
    
    mkdir -p "$backup_dir"
    cd "$backup_dir"
    
    print_status "Creating backup in: $backup_dir"
    
    # Get device details
    get_device_details "$SELECTED_DEVICE"
    
    # Create device info file
    cat > device_info.txt << EOF
Device: $SELECTED_DEVICE
Description: $DEVICE_DESCRIPTION
PSID: $DEVICE_PSID
FW Version: $DEVICE_FW_VERSION
Backup Date: $(date)
EOF

    # Backup operations
    print_status "Backing up firmware binary..."
    if sudo flint -d "$SELECTED_DEVICE" ri firmware.bin 2>> "$ABS_ERROR_FILE"; then
        print_status "✓ Firmware backup completed"
    else
        print_warning "⚠ Firmware backup failed"
    fi
    
    print_status "Backing up firmware configuration..."
    if sudo flint -d "$SELECTED_DEVICE" dc config.ini 2>> "$ABS_ERROR_FILE"; then
        print_status "✓ Configuration backup completed"
    else
        print_warning "⚠ Configuration backup failed"
    fi
    
    print_status "Backing up full query information..."
    if sudo flint -d "$SELECTED_DEVICE" q > query_full.txt 2>> "$ABS_ERROR_FILE"; then
        print_status "✓ Query backup completed"
    else
        print_warning "⚠ Query backup failed"
    fi
    
    # Create checksums
    print_status "Creating checksums..."
    md5sum *.bin *.ini *.txt 2>/dev/null > checksums.md5 || true
    
    # Create restore instructions
    cat > RESTORE_README.txt << EOF
Mellanox HCA Pre-Flash Backup - Restore Instructions
===================================================

Device: $SELECTED_DEVICE
Description: $DEVICE_DESCRIPTION
PSID: $DEVICE_PSID
FW Version: $DEVICE_FW_VERSION
Backup Date: $(date)

This backup was created before flashing firmware: $FIRMWARE_FILE

Restore Commands:
1. To restore firmware: sudo flint -d $SELECTED_DEVICE -i firmware.bin burn
2. If PSID doesn't match: sudo flint -d $SELECTED_DEVICE -i firmware.bin -allow_psid_change burn
3. To restore configuration: sudo flint -d $SELECTED_DEVICE -i config.ini dc

Verify checksums: md5sum -c checksums.md5
EOF
    
    cd "$ABS_FLASH_LOG_DIR"
    print_status "Backup completed successfully"
}

# Flash firmware
flash_firmware() {
    print_header "Flashing Firmware"
    print_warning "WARNING: Flashing firmware carries risks. Do not interrupt the process!"
    print_warning "Ensure stable power supply during flashing."
    echo
    
    while true; do
        read -p "Proceed with flashing firmware? (y/N): " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
            break
        elif [[ "$confirm" =~ ^[Nn]$ ]] || [ -z "$confirm" ]; then
            print_status "Flashing cancelled by user"
            exit 0
        fi
        print_error "Please enter y or n"
    done
    
    print_status "Starting firmware flash..."
    
    # Prepare flash command
    local flash_cmd="sudo flint -d $SELECTED_DEVICE -i $FIRMWARE_FILE"
    
    if [ "$ALLOW_PSID_CHANGE" = true ]; then
        flash_cmd="$flash_cmd -allow_psid_change"
    fi
    
    flash_cmd="$flash_cmd burn"
    
    print_status "Executing: $flash_cmd"
    echo
    
    # Execute flash command
    if eval "$flash_cmd" 2>&1 | tee -a "$ABS_LOG_FILE"; then
        print_status "✓ Firmware flash completed successfully"
        
        # Verify the flash
        print_status "Verifying flashed firmware..."
        if sudo flint -d "$SELECTED_DEVICE" q 2>/dev/null > /tmp/verify_query.txt; then
            NEW_FW_VERSION=$(grep "FW Version:" /tmp/verify_query.txt | head -1 | awk '{print $3}')
            if [ "$NEW_FW_VERSION" = "$FW_VERSION" ]; then
                print_status "✓ Firmware verification successful"
            else
                print_warning "⚠ Firmware version mismatch after flashing"
                print_warning "Expected: $FW_VERSION, Got: $NEW_FW_VERSION"
            fi
            rm -f /tmp/verify_query.txt
        else
            print_warning "⚠ Could not verify firmware after flashing"
        fi
    else
        print_error "✗ Firmware flash failed"
        print_error "Check log file for details: $ABS_LOG_FILE"
        exit 1
    fi
}

# Create post-flash report
create_post_flash_report() {
    print_header "Creating Post-Flash Report"
    
    # Get updated device details
    get_device_details "$SELECTED_DEVICE"
    
    cat > "$ABS_FLASH_LOG_DIR/post_flash_report.txt" << EOF
Mellanox HCA Firmware Flash Report
==================================

Device: $SELECTED_DEVICE
Description: $DEVICE_DESCRIPTION
PSID: $DEVICE_PSID
Original FW Version: $DEVICE_FW_VERSION
New FW Version: $NEW_FW_VERSION
Flash Date: $(date)

Firmware File: $FIRMWARE_FILE
Firmware PSID: $FW_PSID
Firmware Version: $FW_VERSION

Flash Command: $flash_cmd

Backup Location: $backup_dir

Notes:
EOF

    if [ "$ALLOW_PSID_CHANGE" = true ]; then
        echo "- PSID change was allowed during flashing" >> "$ABS_FLASH_LOG_DIR/post_flash_report.txt"
    fi
    
    if [ "$DEVICE_PSID" != "$FW_PSID" ]; then
        echo "- Original PSID ($DEVICE_PSID) differs from firmware PSID ($FW_PSID)" >> "$ABS_FLASH_LOG_DIR/post_flash_report.txt"
    fi
    
    print_status "Post-flash report created: $ABS_FLASH_LOG_DIR/post_flash_report.txt"
}

# Main flashing function
perform_flash() {
    print_header "Starting Firmware Flash Process..."
    
    # Start MST services
    print_status "Starting MST services..."
    if command -v mst &> /dev/null; then
        mst start 2>/dev/null || true
        sleep 2
    fi
    
    create_flash_log_dir
    
    exec > >(tee -a "$ABS_LOG_FILE") 2>&1
    
    print_status "Flash log directory: $ABS_FLASH_LOG_DIR"
    
    select_firmware_file
    verify_firmware_file
    create_backup
    flash_firmware
    create_post_flash_report
    
    # Final summary
    print_header "Firmware Flash Completed Successfully!"
    print_status "Device: $SELECTED_DEVICE"
    print_status "Original FW Version: $DEVICE_FW_VERSION"
    print_status "New FW Version: $NEW_FW_VERSION"
    print_status "Backup location: $backup_dir"
    print_status "Flash log: $ABS_LOG_FILE"
    
    if [ -s "$ABS_ERROR_FILE" ]; then
        echo
        print_warning "Some operations had warnings or errors. Check: $ABS_ERROR_FILE"
    fi
    
    echo
    print_status "It's recommended to reboot the system for the new firmware to take effect."
}

# Main execution flow
main() {
    print_header "Mellanox HCA Firmware Flash Tool"
    echo "This script will help you flash new firmware to your Mellanox HCAs"
    echo
    
    check_dependencies
    discover_mellanox_devices
    select_device
    get_selected_device
    
    echo
    print_status "Selected: $SELECTED_DESCRIPTION"
    
    get_device_details "$SELECTED_DEVICE"
    echo "Device: $SELECTED_DEVICE"
    echo "Description: $DEVICE_DESCRIPTION"
    echo "PSID: $DEVICE_PSID"
    echo "FW Version: $DEVICE_FW_VERSION"
    
    echo
    read -p "Continue with firmware flashing? (y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        print_status "Flashing cancelled by user"
        exit 0
    fi
    
    perform_flash
}

# Run main function
main "$@"