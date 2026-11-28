//
//  FNCompat.h
//  Fenestra
//
//  Portable Mach-O / Darwin ABI definitions used by the Fenestra core.
//  We deliberately avoid <mach-o/loader.h> here so the same code can be
//  compiled for iOS, macOS and a Windows/Linux test host.
//
//  All structures are packed and little-endian (arm64 Mach-O).  Fat headers
//  are big-endian and are handled with explicit byte swaps.
//

#ifndef FN_COMPAT_H
#define FN_COMPAT_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma pack(push, 1)

typedef struct {
    uint32_t magic;
    int32_t  cputype;
    int32_t  cpusubtype;
    uint32_t filetype;
    uint32_t ncmds;
    uint32_t sizeofcmds;
    uint32_t flags;
    uint32_t reserved;
} fn_mach_header_64;

typedef struct {
    uint32_t magic;
    int32_t  cputype;
    int32_t  cpusubtype;
    uint32_t filetype;
    uint32_t ncmds;
    uint32_t sizeofcmds;
    uint32_t flags;
} fn_mach_header;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
} fn_load_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    char     segname[16];
    uint64_t vmaddr;
    uint64_t vmsize;
    uint64_t fileoff;
    uint64_t filesize;
    uint32_t maxprot;
    uint32_t initprot;
    uint32_t nsects;
    uint32_t flags;
} fn_segment_command_64;

typedef struct {
    char     sectname[16];
    char     segname[16];
    uint64_t addr;
    uint64_t size;
    uint32_t offset;
    uint32_t align;
    uint32_t reloff;
    uint32_t nreloc;
    uint32_t flags;
    uint32_t reserved1;
    uint32_t reserved2;
    uint32_t reserved3;
} fn_section_64;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t symoff;
    uint32_t nsyms;
    uint32_t stroff;
    uint32_t strsize;
} fn_symtab_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t ilocalsym;
    uint32_t nlocalsym;
    uint32_t iextdefsym;
    uint32_t nextdefsym;
    uint32_t iundefsym;
    uint32_t nundefsym;
    uint32_t tocoff;
    uint32_t ntoc;
    uint32_t modtaboff;
    uint32_t nmodtab;
    uint32_t extrefsymoff;
    uint32_t nextrefsyms;
    uint32_t indirectsymoff;
    uint32_t nindirectsyms;
    uint32_t extreloff;
    uint32_t nextrel;
    uint32_t locreloff;
    uint32_t nlocrel;
} fn_dysymtab_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t name;          // lc_str offset
    uint32_t timestamp;
    uint32_t current_version;
    uint32_t compatibility_version;
} fn_dylib_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t path;          // lc_str offset
} fn_rpath_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t platform;
    uint32_t minos;
    uint32_t sdk;
    uint32_t ntools;
} fn_build_version_command;

typedef struct {
    uint32_t tool;
    uint32_t version;
} fn_build_tool_version;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t version;
    uint32_t sdk;
} fn_version_min_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint64_t entryoff;
    uint64_t stacksize;
} fn_entry_point_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t flavor;
    uint32_t count;
    // thread state follows
} fn_thread_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t dataoff;
    uint32_t datasize;
} fn_linkedit_data_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t cryptoff;
    uint32_t cryptsize;
    uint32_t cryptid;
    uint32_t pad;
} fn_encryption_info_command_64;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint8_t  uuid[16];
} fn_uuid_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint64_t version;
} fn_source_version_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t offset;
} fn_note_command_prefix;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint64_t vmaddr;
    uint64_t vmsize;
    uint64_t fileoff;
    uint64_t entryoff;
    uint64_t initializer;
} fn_fileset_entry_command;

typedef struct {
    uint32_t n_strx;
    uint8_t  n_type;
    uint8_t  n_sect;
    uint16_t n_desc;
    uint64_t n_value;
} fn_nlist_64;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t offset;
    uint32_t size;
} fn_code_signature_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t dataoff;
    uint32_t datasize;
    uint32_t segname[4];    // 16 bytes, kept raw
} fn_segment_split_info_command;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t dataoff;
    uint32_t datasize;
} fn_dyld_info_command_prefix;

typedef struct {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t dataoff;
    uint32_t datasize;
} fn_function_starts_command;

// ---- Fat / universal binaries (big-endian on disk) ----------------------

typedef struct {
    uint32_t magic;
    uint32_t nfat_arch;
} fn_fat_header;

typedef struct {
    int32_t  cputype;
    int32_t  cpusubtype;
    uint32_t offset;
    uint32_t size;
    uint32_t align;
} fn_fat_arch;

typedef struct {
    uint32_t magic;
    uint32_t nfat_arch;
} fn_fat_header_64;

typedef struct {
    int32_t  cputype;
    int32_t  cpusubtype;
    uint64_t offset;
    uint64_t size;
    uint32_t align;
    uint32_t reserved;
} fn_fat_arch_64;

// ---- dyld chained fixups -------------------------------------------------

typedef struct {
    uint32_t fixups_version;
    uint32_t starts_offset;
    uint32_t imports_offset;
    uint32_t symbols_offset;
    uint32_t imports_count;
    uint32_t imports_format;
    uint32_t symbols_format;
} fn_dyld_chained_fixups_header;

#pragma pack(pop)

// ---- Constants -----------------------------------------------------------

#define FN_MH_MAGIC        0xfeedfaceu
#define FN_MH_MAGIC_64     0xfeedfacfu
#define FN_MH_CIGAM        0xcefaedfeu
#define FN_MH_CIGAM_64     0xcffaedfeu
#define FN_FAT_MAGIC       0xcafebabeu
#define FN_FAT_CIGAM       0xbebafecau
#define FN_FAT_MAGIC_64    0xcafebabfu
#define FN_FAT_CIGAM_64    0xbfbafecau

#define FN_CPU_ARCH_ABI64      0x01000000u
#define FN_CPU_TYPE_X86        7
#define FN_CPU_TYPE_X86_64     (FN_CPU_ARCH_ABI64 | FN_CPU_TYPE_X86)
#define FN_CPU_TYPE_ARM        12
#define FN_CPU_TYPE_ARM64      (FN_CPU_ARCH_ABI64 | FN_CPU_TYPE_ARM)
#define FN_CPU_TYPE_ARM64_32   0x0200000cu
#define FN_CPU_TYPE_POWERPC    18
#define FN_CPU_TYPE_POWERPC64  (FN_CPU_ARCH_ABI64 | FN_CPU_TYPE_POWERPC)

#define FN_CPU_SUBTYPE_MASK    0xff000000u
#define FN_CPU_SUBTYPE_ARM64_ALL 0
#define FN_CPU_SUBTYPE_ARM64_V8  1
#define FN_CPU_SUBTYPE_ARM64E    2

#define FN_MH_OBJECT      1
#define FN_MH_EXECUTE     2
#define FN_MH_FVMLIB      3
#define FN_MH_CORE        4
#define FN_MH_PRELOAD     5
#define FN_MH_DYLIB       6
#define FN_MH_DYLINKER    7
#define FN_MH_BUNDLE      8
#define FN_MH_DYLIB_STUB  9
#define FN_MH_DSYM        10
#define FN_MH_KEXT_BUNDLE 11
#define FN_MH_FILESET     12

#define FN_LC_SEGMENT                   0x1u
#define FN_LC_SYMTAB                    0x2u
#define FN_LC_SYMSEG                    0x3u
#define FN_LC_THREAD                    0x4u
#define FN_LC_UNIXTHREAD                0x5u
#define FN_LC_LOADFVMLIB                0x6u
#define FN_LC_IDFVMLIB                  0x7u
#define FN_LC_IDENT                     0x8u
#define FN_LC_FVMFILE                   0x9u
#define FN_LC_PREPAGE                   0xau
#define FN_LC_DYSYMTAB                  0xbu
#define FN_LC_LOAD_DYLIB                0xcu
#define FN_LC_ID_DYLIB                  0xdu
#define FN_LC_LOAD_DYLINKER             0xeu
#define FN_LC_ID_DYLINKER               0xfu
#define FN_LC_PREBOUND_DYLIB            0x10u
#define FN_LC_ROUTINES                  0x11u
#define FN_LC_SUB_FRAMEWORK             0x12u
#define FN_LC_SUB_UMBRELLA              0x13u
#define FN_LC_SUB_CLIENT                0x14u
#define FN_LC_SUB_LIBRARY               0x15u
#define FN_LC_TWOLEVEL_HINTS            0x16u
#define FN_LC_PREBIND_CKSUM             0x17u
#define FN_LC_LOAD_WEAK_DYLIB           0x80000018u
#define FN_LC_SEGMENT_64                0x19u
#define FN_LC_ROUTINES_64               0x1au
#define FN_LC_UUID                      0x1bu
#define FN_LC_RPATH                     0x8000001cu
#define FN_LC_CODE_SIGNATURE            0x1du
#define FN_LC_SEGMENT_SPLIT_INFO        0x1eu
#define FN_LC_REEXPORT_DYLIB            0x8000001fu
#define FN_LC_LAZY_LOAD_DYLIB           0x20u
#define FN_LC_ENCRYPTION_INFO           0x21u
#define FN_LC_DYLD_INFO                 0x22u
#define FN_LC_DYLD_INFO_ONLY            0x80000022u
#define FN_LC_LOAD_UPWARD_DYLIB         0x80000023u
#define FN_LC_VERSION_MIN_MACOSX        0x24u
#define FN_LC_VERSION_MIN_IPHONEOS      0x25u
#define FN_LC_FUNCTION_STARTS           0x26u
#define FN_LC_DYLD_ENVIRONMENT          0x27u
#define FN_LC_MAIN                      0x80000028u
#define FN_LC_DATA_IN_CODE              0x29u
#define FN_LC_SOURCE_VERSION            0x2au
#define FN_LC_DYLIB_CODE_SIGN_DRS       0x2bu
#define FN_LC_ENCRYPTION_INFO_64        0x2cu
#define FN_LC_LINKER_OPTION             0x2du
#define FN_LC_LINKER_OPTIMIZATION_HINT  0x2eu
#define FN_LC_VERSION_MIN_TVOS          0x2fu
#define FN_LC_VERSION_MIN_WATCHOS       0x30u
#define FN_LC_NOTE                      0x31u
#define FN_LC_BUILD_VERSION             0x32u
#define FN_LC_DYLD_EXPORTS_TRIE         0x80000033u
#define FN_LC_DYLD_CHAINED_FIXUPS       0x80000034u
#define FN_LC_FILESET_ENTRY             0x80000035u
#define FN_LC_ATOM_INFO                 0x36u
#define FN_LC_FUNCTION_VARIANTS         0x37u
#define FN_LC_FUNCTION_VARIANT_FIXUPS   0x38u
#define FN_LC_TARGET_TRIPLE             0x39u

#define FN_PLATFORM_MACOS               1u
#define FN_PLATFORM_IOS                 2u
#define FN_PLATFORM_TVOS                3u
#define FN_PLATFORM_WATCHOS             4u
#define FN_PLATFORM_BRIDGEOS            5u
#define FN_PLATFORM_MACCATALYST         6u
#define FN_PLATFORM_IOSSIMULATOR        7u
#define FN_PLATFORM_TVOSSIMULATOR       8u
#define FN_PLATFORM_WATCHOSSIMULATOR    9u
#define FN_PLATFORM_DRIVERKIT           10u
#define FN_PLATFORM_VISIONOS            11u
#define FN_PLATFORM_VISIONOSSIMULATOR   12u

#define FN_N_STAB  0xe0u
#define FN_N_PEXT  0x10u
#define FN_N_TYPE  0x0eu
#define FN_N_EXT   0x01u
#define FN_N_UNDF  0x0u
#define FN_N_ABS   0x2u
#define FN_N_SECT  0xeu
#define FN_N_PBUD  0xcu
#define FN_N_INDR  0xau

#define FN_SELF_LIBRARY_ORDINAL       0x0u
#define FN_MAX_LIBRARY_ORDINAL        0xfdu
#define FN_DYNAMIC_LOOKUP_ORDINAL     0xfeu
#define FN_EXECUTABLE_ORDINAL         0xffu

#define FN_S_ATTR_PURE_INSTRUCTIONS   0x80000000u
#define FN_S_ATTR_SOME_INSTRUCTIONS   0x00000400u
#define FN_S_ZEROFILL                 0x1u
#define FN_S_GB_ZEROFILL              0xcu
#define FN_S_THREAD_LOCAL_ZEROFILL    0x12u

#define FN_ARM_THREAD_STATE64         6u
#define FN_ARM_THREAD_STATE64_COUNT   68u

#define FN_GET_LIBRARY_ORDINAL(n_desc) (((n_desc) >> 8) & 0xffu)
#define FN_SET_LIBRARY_ORDINAL(n_desc, ordinal) \
    ((uint16_t)(((n_desc) & 0x00ffu) | (((ordinal) & 0xffu) << 8)))

static inline uint32_t FNVersionMake(uint32_t major, uint32_t minor, uint32_t patch) {
    return ((major & 0xffffu) << 16) | ((minor & 0xffu) << 8) | (patch & 0xffu);
}
static inline uint32_t FNVersionMajor(uint32_t v) { return (v >> 16) & 0xffffu; }
static inline uint32_t FNVersionMinor(uint32_t v) { return (v >> 8) & 0xffu; }
static inline uint32_t FNVersionPatch(uint32_t v) { return v & 0xffu; }

static inline uint32_t FNBswap32(uint32_t v) {
    return ((v & 0x000000ffu) << 24) |
           ((v & 0x0000ff00u) << 8)  |
           ((v & 0x00ff0000u) >> 8)  |
           ((v & 0xff000000u) >> 24);
}
static inline uint64_t FNBswap64(uint64_t v) {
    return ((uint64_t)FNBswap32((uint32_t)v) << 32) | FNBswap32((uint32_t)(v >> 32));
}

static inline bool FNIsArm64Cpu(int32_t cputype) {
    return cputype == FN_CPU_TYPE_ARM64 || cputype == FN_CPU_TYPE_ARM64_32;
}
static inline bool FNIsArm64eCpu(int32_t cputype, int32_t cpusubtype) {
    return cputype == FN_CPU_TYPE_ARM64 &&
           ((cpusubtype & ~FN_CPU_SUBTYPE_MASK) == FN_CPU_SUBTYPE_ARM64E);
}

#ifdef __cplusplus
}
#endif

#endif // FN_COMPAT_H
