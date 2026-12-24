/* fuse_strip_check.c -- 把固件里那段【重叠条带】循环原样搬到主机上跑,打出每条带的参数表,
 *   再和 models/fuse_strip_ref.py 的表 diff。
 *   目的:C 是我照 Python 手抄的,抄错一个表达式在板上就是「接缝那几行不对」的数值 bug。
 *   这里只抄【算术】,不碰任何硬件/CSR。变量名与模板里完全一致。
 *   编译: gcc -O0 -o fuse_strip_check fuse_strip_check.c
 */
#include <stdio.h>

#define C8_TIN  32
#define C8_POUT 32
#define DAT_BUF_BYTES (1u<<17)
#define NO_BORDER 0
#define IY_ADJ 0

typedef struct { int cin, cout, k, s, p, hin, hout; } L_t;

static void plan(const char *name, const L_t *l, const L_t *d)
{
    int CHIN_PAD_L = ((l->cin) + C8_TIN - 1) / C8_TIN * C8_TIN;
    int rows_fit   = DAT_BUF_BYTES / (l->hin * CHIN_PAD_L);
    int IBRD       = NO_BORDER ? 0 : 1;

    /* ---- 以下与 models/templates/cnn_mobilenet.c.tmpl 的 FUSE_MULTISTRIP 分支逐行相同 ---- */
    int oc_max  = (rows_fit - l->k) / l->s + 1;
    int ohd_max = (oc_max - d->k) / d->s + 1;
    if (ohd_max < 1) ohd_max = 1;
    if (ohd_max > d->hout) ohd_max = d->hout;

    printf("# %s rows_fit=%d\n", name, rows_fit);
    for (int oyd = 0; oyd < d->hout; oyd += ohd_max) {
        int ohd   = (oyd + ohd_max <= d->hout) ? ohd_max : (d->hout - oyd);
        int first = oyd * d->s - d->p;
        int ptr   = (first < 0) ? 0 : first;
        int dpy   = (first < 0) ? -first : 0;
        int last  = (oyd + ohd - 1) * d->s + d->k - 1 - d->p;
        int end   = (last + 1 < d->hin) ? (last + 1) : d->hin;
        int crows = end - ptr;
        int ihf   = (crows - 1) * l->s + l->k;
        int iyf   = ptr * l->s + ((l->p || !IBRD) ? 0 : 1) - IY_ADJ;
        printf("%d %d %d %d %d %d %d\n", oyd, ohd, dpy, crows, ptr, ihf, iyf);
    }
}

int main(void)
{
    L_t L0 = {3, 32, 3, 2, 1, 224, 112};
    L_t L1 = {32, 32, 3, 1, 1, 112, 112};
    L_t L3 = {16, 96, 1, 1, 0, 112, 112};
    L_t L4 = {96, 96, 3, 2, 1, 112, 56};
    L_t L6 = {24, 144, 1, 1, 0, 56, 56};
    L_t L7 = {144, 144, 3, 1, 1, 56, 56};
    plan("L3->L4", &L3, &L4);
    plan("L0->L1", &L0, &L1);
    plan("L6->L7", &L6, &L7);
    return 0;
}
