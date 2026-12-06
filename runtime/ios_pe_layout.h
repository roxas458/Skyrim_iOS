/* iOS-specific fail-closed PE32 mapping bounds. No executable modification. */
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>

static inline uint16_t ios_pe_u16(const uint8_t *p) {
    return (uint16_t)p[0] | (uint16_t)p[1] << 8;
}
static inline uint32_t ios_pe_u32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 |
           (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}
static inline int ios_pe_range(uint64_t off,uint64_t size,uint64_t limit) {
    return off<=limit && size<=limit-off;
}
/* Returns NULL only for acceptable layout. This is not a full PE validator:
 * nested import/export/relocation records still need independent validation. */
static inline const char *ios_pe_layout(const uint8_t *b,size_t n,
                                       uint32_t base_override,int dll) {
    if(!b || n<64 || b[0]!='M' || b[1]!='Z')return "invalid DOS header";
    uint32_t pe=ios_pe_u32(b+60);
    if(pe<64 || !ios_pe_range(pe,24,n) || memcmp(b+pe,"PE\0\0",4))return "invalid PE header";
    unsigned count=ios_pe_u16(b+pe+6),optsize=ios_pe_u16(b+pe+20),flags=ios_pe_u16(b+pe+22);
    if(ios_pe_u16(b+pe+4)!=0x14c || !(flags&2) || !!(flags&0x2000)!=!!dll)
        return "unexpected PE32 module type";
    uint64_t opt=(uint64_t)pe+24,table=opt+optsize;
    if(!count || count>96 || optsize<176 || !ios_pe_range(opt,optsize,n) ||
       !ios_pe_range(table,40u*count,n) || ios_pe_u16(b+opt)!=0x10b)
        return "invalid optional header or section table";
    uint32_t dirs=ios_pe_u32(b+opt+92);
    if(dirs<10 || dirs>16 || 96+8*dirs>optsize)return "invalid directory count";
    uint32_t preferred=ios_pe_u32(b+opt+28),base=base_override?base_override:preferred;
    uint32_t image=ios_pe_u32(b+opt+56),headers=ios_pe_u32(b+opt+60);
    uint32_t entry=ios_pe_u32(b+opt+16);
    /* Match the four fixed guest slots used by the existing module registry. */
    uint32_t end=base==0x00400000u?0x08000000u:
                 base==0x08000000u?0x09000000u:
                 base==0x09000000u?0x0a000000u:
                 base==0x0a000000u?0x10000000u:0;
    if(!end || !image || image>end-base || headers<table+40u*count ||
       headers>image || headers>n || (!entry && !dll) || entry>=image)
        return "module exceeds guest image slot or has invalid headers/entry";
    int entry_mapped=!entry;
    for(unsigned i=0;i<count;i++) {
        const uint8_t *s=b+table+40u*i;
        /* Known protected sections are unsupported; do not alter them. */
        if(!memcmp(s,".bind",6))return "protected image unsupported";
        uint32_t vs=ios_pe_u32(s+8),va=ios_pe_u32(s+12),
                 rs=ios_pe_u32(s+16),raw=ios_pe_u32(s+20);
        uint32_t extent=vs>rs?vs:rs;
        if((extent && (va<headers || !ios_pe_range(va,extent,image))) ||
           (rs && (raw<headers || !ios_pe_range(raw,rs,n))))
            return "section outside image or file";
        if(entry>=va && entry-va<(vs && vs<rs?vs:rs))entry_mapped=1;
        for(unsigned j=0;j<i;j++) {
            const uint8_t *t=b+table+40u*j;
            uint32_t tv=ios_pe_u32(t+8),ta=ios_pe_u32(t+12),
                     tr=ios_pe_u32(t+16),tp=ios_pe_u32(t+20);
            uint32_t te=tv>tr?tv:tr;
            if(extent && te && (uint64_t)va<(uint64_t)ta+te && (uint64_t)ta<(uint64_t)va+extent)
                return "overlapping virtual sections";
            if(rs && tr && (uint64_t)raw<(uint64_t)tp+tr && (uint64_t)tp<(uint64_t)raw+rs)
                return "overlapping file sections";
        }
    }
    if(!entry_mapped)return "entry outside mapped file data";
    const unsigned used[]={0,1,5,9};
    const unsigned minimum[]={40,20,8,24};
    for(unsigned i=0;i<4;i++) {
        uint32_t rva=ios_pe_u32(b+opt+96+8*used[i]);
        uint32_t size=ios_pe_u32(b+opt+100+8*used[i]);
        if(!!rva!=!!size || (rva && (size<minimum[i] || !ios_pe_range(rva,size,image))))
            return "invalid PE data directory";
        if(used[i]==5 && base!=preferred && !rva)return "missing relocation directory";
    }
    return NULL;
}
