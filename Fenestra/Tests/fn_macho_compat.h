// Minimal <mach-o/loader.h> subset so FNMachO.c can be unit-tested on Linux.
#include <stdint.h>
#define MH_MAGIC_64 0xfeedfacf
#define CPU_TYPE_ARM64 0x0100000c
#define LC_LOAD_DYLIB 0xc
#define LC_LOAD_WEAK_DYLIB 0x80000018
#define LC_REEXPORT_DYLIB 0x8000001f
#define LC_LAZY_LOAD_DYLIB 0x20
#define LC_LOAD_UPWARD_DYLIB 0x80000023
struct mach_header_64 { uint32_t magic; int32_t cputype; int32_t cpusubtype; uint32_t filetype; uint32_t ncmds; uint32_t sizeofcmds; uint32_t flags; uint32_t reserved; };
struct load_command { uint32_t cmd; uint32_t cmdsize; };
union lc_str { uint32_t offset; };
struct dylib { union lc_str name; uint32_t timestamp; uint32_t current_version; uint32_t compatibility_version; };
struct dylib_command { uint32_t cmd; uint32_t cmdsize; struct dylib dylib; };
struct build_version_command { uint32_t cmd; uint32_t cmdsize; uint32_t platform; uint32_t minos; uint32_t sdk; uint32_t ntools; };
struct version_min_command { uint32_t cmd; uint32_t cmdsize; uint32_t version; uint32_t sdk; };
