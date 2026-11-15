#!/bin/bash
#
# Copyright 2023 DEVMFC
#
# AML Partition table is at the beginning of the reserved partition
# 32 MiB after the
# 4 MiB bootloader 
# 36 MiB thus. The Partition table has 
# 24 bytes partition table header
# 40 bytes partition entry, max 32 times
# 1304 bytes in total max.
# 
# 0054504d	4d 50 54 00  MPT.  MAGIC		header=24 bytes
# 302e3130	30 31 2e 30  01.0  version1
# 30302e30	30 2e 30 30  0.00  version2
# 00000000	00 00 00 00  ....  reserved
# 00000014	14 00 00 00  ....  partition count (0x14) max=32
# f55a57fc	fc 57 5a f5  .WZ.  checksum, following are part entries:
# 
# 746f6f62	62 6f 6f 74  boot  char[16] name Total entry=40 bytes
# 64616f6c	6c 6f 61 64  load  
# 00007265	65 72 00 00  er..  
# 00000000	00 00 00 00  ....  
# 00400000	00 00 40 00  ..@.  uint64 byte size low
# 00000000	00 00 00 00  ....  uint64 byte size high
# 00000000	00 00 00 00  ....  uint64 byte offset low
# 00000000	00 00 00 00  ....  uint64 byte offset high
# 00000000	00 00 00 00  ....  uint32 flags
# 00000000	00 00 00 00  ....  uint32 padding = 0
# 
# 65736572	72 65 73 65  rese  
# 64657672	72 76 65 64  rved
# 00000000	00 00 00 00  ....
# 00000000	00 00 00 00  ....
# 04000000	00 00 00 04  ....
# 00000000	00 00 00 00  ....
# 02400000	00 00 40 02  ..@.
# 00000000	00 00 00 00  ....
# 00000000	00 00 00 00  ....
# 00000000	00 00 00 00  ....
# ....

set -Eeu


# 746f6f62	62 6f 6f 74  boot  
# 64616f6c	6c 6f 61 64  load  
# 00007265	65 72 00 00  er.. 
# tostr 746f6f62 64616f6c 00007265 => bootloader
tostr() {
	local str i
	while(($#)); do
		i=$(( ${i:-0}==0 ? 6 : i-2 ))
		[[ ${1:$i:2} = 00 ]] && echo -e "${str}" && return 
		str+="\x${1:$i:2}"
		[[ $i = 0 ]] && shift
	done
	echo -e "${str}" 
}

## aml_part.parse @PART_TABLE /dev/mmcblk1 [offset]
aml_part.parse() {
	declare -Ag ${1:1}
	declare -n pt=${1:1}
	local path=${2:-/dev/mmcblk1}
	local table_offset=${3:-36M}
	local this=${1:1}
	
	[[ -z ${3:-} ]] && [[ -f ${path} ]] && table_offset=0
	
	eval "$this.print() { aml_part.print @$this \"\$@\"; }"
	
	local table=( $(od -An -w4 -t x4 -v --skip-bytes=${table_offset} --read-bytes=1304  ${path}) )

	# Validate header
	[[ ${table[0]} = 0054504d ]] && 
	[[ ${table[1]} = 302e3130 ]] &&
	[[ ${table[2]} = 30302e30 ]] &&
	[[ ${table[3]} = 00000000 ]] || { echo "Invalid MPT header!">&2 ; return 1; }
	
	pt[count]=$((0x${table[4]}))
	pt[checksum]=$((0x${table[5]}))
	
	for ((part_id=0;part_id<pt[count];part_id++)); do
		i=$((6 + part_id * 10))
		name=$(tostr ${table[i]} ${table[i+1]} ${table[i+2]} ${table[i+3]})
		pt[${part_id}.name]=${name}
		pt[${name}]=${part_id}
		pt[${part_id}.offset]=$((0x${table[i+7]}${table[i+6]})) # byte offset
		pt[${part_id}.size]=$((0x${table[i+5]}${table[i+4]}))	# byte size
		pt[${part_id}.flags]=${table[i+8]}	# 1=boot 2=?? 4=user
	done
}

aml_part.print() {
	declare -n this=${1:1}
	local byte_end_offset i
	
	echo "Found valid Amlogic Partition Table with ${PARTS[count]} partitions"
	echo ======================================================================
	for ((i=0;i<this[count];i++)); do
		if (( ${byte_end_offset:=0} < this[$i.offset] )); then
			printf "  ---------------------\n  ####  GAP %d MiB  ####\n" $(( (this[$i.offset] - byte_end_offset) / 1024 / 1024 ))
		fi
	
		printf "%d MiB --- offset: 0x%x B --- %d B --- %d s ---\n" $((this[$i.offset]/1024/1024)) ${this[$i.offset]} ${this[$i.offset]} $((this[$i.offset]/512))
		printf "\tname:\t%s\n" ${this[$i.name]} 
		printf "\tflags:\t%d\n" ${this[$i.flags]} 
		printf "\tsize:\t%d MiB \t0x%x B  \n" $((this[$i.size]/1024/1024))  ${this[$i.size]}
		byte_end_offset=$(( this[$i.offset] + this[$i.size] ))
		printf "\tend:\t%d MiB \t0x%x B  \n" $((byte_end_offset/1024/1024)) $byte_end_offset
	done
	echo ====================================================================
}

aml_part.parse @PARTS ${1:-}

if [[ -n ${2:-} ]]; then
	found=${PARTS[${2}]-}
	if [[ -z $found ]]; then
		echo "Partition [${2}] not found" >&2
		exit 1
	fi
		
	echo "Found: ${found}" >&2
	echo "offset: ${PARTS[${found}.offset]}" >&2
	echo "size: ${PARTS[${found}.size]}" >&2
	echo -e "dev\t\tnr\tname\toffset\t\tsize\tend\t\tflags" >&2
	echo -e "${1:-}\t${found}\t${2}\t${PARTS[${found}.offset]}\t${PARTS[${found}.size]}\t$(( PARTS[$found.offset] + PARTS[$found.size] ))\t${PARTS[${found}.flags]}"
else
	PARTS.print
fi





