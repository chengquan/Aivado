// Host-side harness for the size checks of acc_demo.c (no hardware, no /dev node).
// It includes acc_demo.c, replaces the driver's DMA pool with a 4MB heap block and runs one
// operator command. The "hardware" never answers, so a run that gets past the size checks ends
// in a timeout / mismatch; what the test looks at is (1) whether an oversized or illegal request
// was refused and (2) whether anything was written outside the pool (AddressSanitizer).
#define main acc_demo_main
#include "../acc_demo.c"
#undef main
int main(int argc,char**argv){
    if(argc<2) return 9;
    yacc_dma_size=4u<<20; yacc_dma=calloc(1,yacc_dma_size); yacc_dma_phys=0x80000000ul;
    yacc_csr=calloc(1,ACC_CSR_MAP_LEN);
    regions_init();
    for(int i=0; OPS[i].name; i++)
        if(!strcmp(argv[1],OPS[i].name)){ int rc=OPS[i].fn(argc-2,argv+2); printf("RC=%d\n",rc); return 0; }
    return 9;
}
