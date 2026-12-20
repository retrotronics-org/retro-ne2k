;*****************************************************************************
; AXPKT - Packet driver for the ASIX AX88796B on an 8-bit ISA / Tandy PLUS bus
;
; Target: Tandy 1000 EX/HX PLUS-bus Ethernet card (AX88796B, 8-bit SD0-SD7,
;         16V8 address decoder, 93C46 EEPROM).  Runs on any 8088 or later.
;
; Packet Driver Specification 1.09, class 1 (DIX Ethernet), basic+extended.
;
; Key differences from the stock NE2000 drivers:
;   * DCR.WTS = 0: true byte-wide remote DMA.  Each data-port access moves
;     exactly one byte; no word-mode/byte-I/O mismatch.
;   * BTCR (offset 15h) = 30h: IRQ output push-pull, active HIGH.  Power-on
;     default (and the EEPROM in this project) is open-drain/active LOW,
;     which an edge-triggered ISA 8259 never sees.
;   * Only 8086 instructions (no 186/386 opcodes).
;   * Interrupts are verified at load time (remote-DMA-complete self test).
;   * Edge-triggered PIC safe: chip IMR is dropped to 0 on entry to the
;     handler and re-armed on exit so any still-pending event re-asserts INT.
;
; Usage:  AXPKT [-u] [-m xx:xx:xx:xx:xx:xx] [packet_int [irq [io_base]]]
;         defaults: 0x60 3 0x300.  Numbers: 0x.. = hex, otherwise decimal.
;
; Build (Open Watcom):  wasm -q -0 axpkt.asm
;                       wlink format dos com file axpkt.o name axpkt.com
;*****************************************************************************

        .8086

; ---- DP8390 core registers (page 0 unless noted) -------------------------
R_CR      equ 00h
R_PSTART  equ 01h
R_PSTOP   equ 02h
R_BNRY    equ 03h
R_TPSR    equ 04h       ; write
R_TBCR0   equ 05h
R_TBCR1   equ 06h
R_ISR     equ 07h
R_RSAR0   equ 08h
R_RSAR1   equ 09h
R_RBCR0   equ 0Ah
R_RBCR1   equ 0Bh
R_RCR     equ 0Ch       ; write
R_TCR     equ 0Dh       ; write
R_DCR     equ 0Eh       ; write
R_IMR     equ 0Fh       ; write
R_CNTR0   equ 0Dh       ; read
R_PAR0    equ 01h       ; page 1
R_CURR    equ 07h       ; page 1
R_MAR0    equ 08h       ; page 1
; ---- AX88796B / NE2000 ASIC registers (page 0) ---------------------------
R_DATA    equ 10h
R_BTCR    equ 15h       ; AX88796B: bit5 IRQ push-pull, bit4 IRQ active high
R_DSR     equ 17h       ; AX88796B: bit4 D_RDY, bit3 =0, bit2 100M, bit1 FDX, bit0 link
R_RESET   equ 1Fh       ; read = soft reset

; ---- CR values -----------------------------------------------------------
CR_STOP   equ 21h       ; page0, abort DMA, stop
CR_START  equ 22h       ; page0, abort DMA, start
CR_P1STOP equ 61h       ; page1, stop
CR_P1RUN  equ 62h       ; page1, start
CR_RREAD  equ 0Ah       ; remote read, start
CR_RWRITE equ 12h       ; remote write, start
CR_XMIT   equ 26h       ; transmit, start

; ---- ISR bits ------------------------------------------------------------
I_PRX     equ 01h
I_PTX     equ 02h
I_RXE     equ 04h
I_TXE     equ 08h
I_OVW     equ 10h
I_CNT     equ 20h
I_RDC     equ 40h
I_RST     equ 80h
IMR_RUN   equ I_PRX+I_RXE+I_OVW+I_CNT

; ---- NIC buffer memory (16 KB SRAM at 4000h-7FFFh) -----------------------
TX_PAGE   equ 40h
RX_START  equ 46h
RX_STOP   equ 80h

; ---- Packet driver constants --------------------------------------------
IF_CLASS  equ 1
IF_TYPE   equ 54        ; NE2000
FUNC_LVL  equ 2         ; basic + extended
MAX_HANDLES equ 10
HSIZE     equ 14
H_USED    equ 0
H_TLEN    equ 1
H_TYPE    equ 2
H_RECV    equ 10
LA_LEN    equ 32        ; lookahead bytes read before the first upcall
MAX_MC    equ 16
ETH_MIN   equ 60
ETH_MAX   equ 1514

BAD_HANDLE     equ 1
NO_CLASS       equ 2
NO_TYPE        equ 3
NO_NUMBER      equ 4
BAD_TYPE       equ 5
NO_MULTICAST   equ 6
CANT_TERMINATE equ 7
BAD_MODE       equ 8
NO_SPACE       equ 9
TYPE_INUSE     equ 10
BAD_COMMAND    equ 11
CANT_SEND      equ 12
CANT_SET       equ 13
BAD_ADDRESS    equ 14
CANT_RESET     equ 15

; ---- saved register frame on caller stack (BP-relative) ------------------
F_AX equ 0
F_BX equ 2
F_CX equ 4
F_DX equ 6
F_SI equ 8
F_DI equ 10
F_BP equ 12
F_ES equ 14
F_DS equ 16
F_IP equ 18
F_CS equ 20
F_FL equ 22

; DX = io_base + reg
IOR     macro   rg
        mov     dx,word ptr cs:[io_base]
        add     dx,rg
        endm

; write constant to chip register
WRR     macro   rg,val
        IOR     rg
        mov     al,val
        out     dx,al
        endm

INC32   macro   v
        add     word ptr cs:[v],1
        adc     word ptr cs:[v+2],0
        endm

ADD32   macro   v,r
        add     word ptr cs:[v],r
        adc     word ptr cs:[v+2],0
        endm

_TEXT   segment byte public 'CODE'
        assume  cs:_TEXT, ds:_TEXT, es:nothing, ss:nothing
        org     100h
start:  jmp     install

;=============================================================================
; Resident data
;=============================================================================
io_base   dw 300h
irq_num   db 3
pkt_int   db 60h
pic_mask  dw 21h        ; PIC mask (OCW1) port
irq_bit   db 08h
on_slave  db 0
irq_vecno db 0Bh
orig_pic  db 0          ; original state of our PIC mask bit
old_irq   dd 0
old_pkt   dd 0
is_ax     db 0          ; 1 = AX88796B detected (BTCR/DSR present)
ax_seen   db 0          ; last reset saw DSR with D_RDY and bit3 = 0
dcr_val   db 48h        ; 48h generic 8390, 00h AX88796B (only WTS defined)
in_isr    db 0
in_ovw    db 0
imr_val   db 0
mac       db 6 dup(0)
rcv_mode  dw 3
next_pkt  db RX_START+1
tx_busy   db 0
tx_pend   db 0
irq_seen  db 0
mc_count  dw 0
mc_list   db MAX_MC*6 dup(0)
mar       db 8 dup(0)
rcr_tab   db 20h,00h,04h,0Ch,0Ch,1Ch    ; RCR for receive modes 1..6

stats     label byte
st_pin    dd 0
st_pout   dd 0
st_bin    dd 0
st_bout   dd 0
st_ein    dd 0
st_eout   dd 0
st_lost   dd 0

handles   db MAX_HANDLES*HSIZE dup(0)

up_recv   dd 0
up_handle dw 0
up_len    dw 0
up_buf    dd 0
la_cnt    dw 0
hdr       db 4 dup(0)
lookbuf   db LA_LEN dup(0)
sv_sp     dw 0
sv_ss     dw 0
drv_name  db 'AX88796B-8bit',0

func_tab  dw f_driver_info, f_access_type, f_release_type, f_send_pkt
          dw f_terminate, f_get_address, f_reset_if
          dw f_set_rcv_mode, f_get_rcv_mode, f_set_mcast, f_get_mcast
          dw f_get_stats, f_set_address

;=============================================================================
; Packet driver API entry
;=============================================================================
pkt_entry:
        jmp     short pkt_main
        nop
        db      'PKT DRVR',0
pkt_main:
        sti
        push    ds
        push    es
        push    bp
        push    di
        push    si
        push    dx
        push    cx
        push    bx
        push    ax
        mov     bp,sp
        cld
        push    cs
        pop     ds
        and     word ptr [bp+F_FL],0FFFEh
        mov     bl,ah
        cmp     bl,1
        jb      pk_bad
        cmp     bl,7
        jbe     pk_lo
        cmp     bl,20
        jb      pk_bad
        cmp     bl,25
        ja      pk_bad
        sub     bl,13
        jmp     short pk_go
pk_lo:  dec     bl
pk_go:  xor     bh,bh
        shl     bx,1
        call    word ptr func_tab[bx]
        jnc     pk_ret
pk_err: mov     byte ptr [bp+F_DX+1],dh
        or      word ptr [bp+F_FL],1
pk_ret: pop     ax
        pop     bx
        pop     cx
        pop     dx
        pop     si
        pop     di
        pop     bp
        pop     es
        pop     ds
        iret
pk_bad: mov     dh,BAD_COMMAND
        jmp     short pk_err

err_ret:                        ; DH = error code
        stc
        ret

; validate handle in frame BX -> BX = handle struct; CF+DH on error
get_handle:
        mov     ax,[bp+F_BX]
        dec     ax
        cmp     ax,MAX_HANDLES
        jae     gh_bad
        mov     bl,HSIZE
        mul     bl
        add     ax,offset handles
        mov     bx,ax
        cmp     byte ptr [bx+H_USED],0
        je      gh_bad
        clc
        ret
gh_bad: mov     dh,BAD_HANDLE
        stc
        ret

; BX = handle struct -> AX = handle number
handle_num:
        mov     ax,bx
        sub     ax,offset handles
        mov     dl,HSIZE
        div     dl
        xor     ah,ah
        inc     ax
        ret

;--- 1: driver_info ----------------------------------------------------------
f_driver_info:
        mov     word ptr [bp+F_BX],1
        mov     word ptr [bp+F_CX],IF_CLASS*256
        mov     word ptr [bp+F_DX],IF_TYPE
        mov     word ptr [bp+F_SI],offset drv_name
        mov     word ptr [bp+F_DS],cs
        mov     byte ptr [bp+F_AX],FUNC_LVL
        clc
        ret

;--- 2: access_type ----------------------------------------------------------
f_access_type:
        mov     dh,NO_CLASS
        cmp     byte ptr [bp+F_AX],IF_CLASS
        jne     err_ret
        mov     dh,NO_TYPE
        mov     ax,[bp+F_BX]
        cmp     ax,0FFFFh
        je      at1
        cmp     ax,IF_TYPE
        jne     err_ret
at1:    mov     dh,NO_NUMBER
        cmp     byte ptr [bp+F_DX],0
        jne     err_ret
        mov     dh,BAD_TYPE
        mov     cx,[bp+F_CX]
        cmp     cx,8
        ja      err_ret
        mov     bx,offset handles
        xor     di,di                   ; first free slot
        mov     dx,MAX_HANDLES
at_lp:  cmp     byte ptr [bx+H_USED],0
        jne     at_used
        or      di,di
        jnz     at_nx
        mov     di,bx
        jmp     short at_nx
at_used:
        cmp     [bx+H_TLEN],cl
        jne     at_nx
        jcxz    at_dup
        push    cx
        push    di
        mov     si,[bp+F_SI]
        push    cs
        pop     es
        lea     di,[bx+H_TYPE]
        mov     ds,[bp+F_DS]
        repe    cmpsb
        push    cs
        pop     ds
        pop     di
        pop     cx
        je      at_dup
at_nx:  add     bx,HSIZE
        dec     dx
        jnz     at_lp
        mov     dh,NO_SPACE
        or      di,di
        jz      err_ret
        mov     bx,di
        mov     [bx+H_TLEN],cl
        push    cs
        pop     es
        lea     di,[bx+H_TYPE]
        mov     si,[bp+F_SI]
        mov     ds,[bp+F_DS]
        rep     movsb
        push    cs
        pop     ds
        mov     ax,[bp+F_DI]
        mov     word ptr [bx+H_RECV],ax
        mov     ax,[bp+F_ES]
        mov     word ptr [bx+H_RECV+2],ax
        mov     byte ptr [bx+H_USED],1  ; publish last (ISR may be scanning)
        call    handle_num
        mov     [bp+F_AX],ax
        clc
        ret
at_dup: mov     dh,TYPE_INUSE
        stc
        ret

;--- 3: release_type ---------------------------------------------------------
f_release_type:
        call    get_handle
        jc      rt_r
        mov     byte ptr [bx+H_USED],0
        clc
rt_r:   ret

;--- 4: send_pkt -------------------------------------------------------------
f_send_pkt:
        mov     cx,[bp+F_CX]
        jcxz    sp_bad
        cmp     cx,ETH_MAX
        ja      sp_bad
        mov     si,[bp+F_SI]
        mov     es,[bp+F_DS]
        call    do_send
        jc      sp_bad
        ret
sp_bad: mov     dh,CANT_SEND
        stc
        ret

;--- 5: terminate ------------------------------------------------------------
f_terminate:
        call    get_handle
        jc      ft_r
        mov     dh,CANT_TERMINATE
        cmp     in_isr,0                ; not from inside a receive upcall
        jne     err_ret
        call    count_handles
        cmp     ax,1                    ; other clients still attached
        ja      err_ret
        call    do_terminate
        jnc     ft_r
        mov     dh,CANT_TERMINATE
        stc
ft_r:   ret

;--- 6: get_address ----------------------------------------------------------
f_get_address:
        call    get_handle
        jc      ga_r
        mov     dh,NO_SPACE
        cmp     word ptr [bp+F_CX],6
        jb      err_ret
        mov     es,[bp+F_ES]
        mov     di,[bp+F_DI]
        mov     si,offset mac
        mov     cx,6
        rep     movsb
        mov     word ptr [bp+F_CX],6
        clc
ga_r:   ret

;--- 7: reset_interface ------------------------------------------------------
f_reset_if:
        call    get_handle
        jc      ri_r
        mov     dh,CANT_RESET
        cmp     in_isr,0
        jne     ri_no
        call    count_handles
        cmp     ax,1
        ja      ri_no
        call    irq_off
        push    ax
        call    chip_init
        pop     ax
        pushf
        call    irq_restore
        popf
        mov     dh,CANT_RESET
ri_r:   ret
ri_no:  stc
        ret

; AX = number of open handles
count_handles:
        push    bx
        push    cx
        mov     bx,offset handles
        mov     cx,MAX_HANDLES
        xor     ax,ax
ch_lp:  cmp     byte ptr [bx+H_USED],0
        je      ch_nx
        inc     ax
ch_nx:  add     bx,HSIZE
        loop    ch_lp
        pop     cx
        pop     bx
        ret

;--- 20: set_rcv_mode --------------------------------------------------------
f_set_rcv_mode:
        call    get_handle
        jc      sr_r
        mov     dh,BAD_MODE
        mov     cx,[bp+F_CX]
        cmp     cx,1
        jb      err_ret
        cmp     cx,6
        ja      err_ret
        mov     rcv_mode,cx
        call    apply_rcv
        clc
sr_r:   ret

;--- 21: get_rcv_mode --------------------------------------------------------
f_get_rcv_mode:
        call    get_handle
        jc      gr_r
        mov     ax,rcv_mode
        mov     [bp+F_AX],ax
        clc
gr_r:   ret

;--- 22: set_multicast_list --------------------------------------------------
f_set_mcast:
        mov     ax,[bp+F_CX]
        xor     dx,dx
        mov     bx,6
        div     bx
        or      dx,dx
        mov     dh,BAD_ADDRESS
        jnz     err_ret
        mov     dh,NO_SPACE
        cmp     ax,MAX_MC
        ja      err_ret
        mov     mc_count,ax
        mov     cx,[bp+F_CX]
        push    cs
        pop     es
        mov     di,offset mc_list
        mov     si,[bp+F_DI]
        mov     ds,[bp+F_ES]
        rep     movsb
        push    cs
        pop     ds
        call    apply_rcv
        clc
        ret

;--- 23: get_multicast_list --------------------------------------------------
f_get_mcast:
        mov     word ptr [bp+F_ES],cs
        mov     word ptr [bp+F_DI],offset mc_list
        mov     ax,mc_count
        mov     cx,6
        mul     cx
        mov     [bp+F_CX],ax
        clc
        ret

;--- 24: get_statistics ------------------------------------------------------
f_get_stats:
        call    get_handle
        jc      gs_r
        mov     word ptr [bp+F_DS],cs
        mov     word ptr [bp+F_SI],offset stats
        clc
gs_r:   ret

;--- 25: set_address ---------------------------------------------------------
f_set_address:
        mov     dh,BAD_ADDRESS
        cmp     word ptr [bp+F_CX],6
        jne     err_ret
        mov     bx,offset handles       ; refuse if more than one handle open
        mov     cx,MAX_HANDLES
        xor     ax,ax
sa_lp:  cmp     byte ptr [bx+H_USED],0
        je      sa_nx
        inc     ax
sa_nx:  add     bx,HSIZE
        loop    sa_lp
        mov     dh,CANT_SET
        cmp     ax,1
        ja      err_ret
        push    cs
        pop     es
        mov     di,offset mac
        mov     si,[bp+F_DI]
        mov     ds,[bp+F_ES]
        mov     cx,6
        rep     movsb
        push    cs
        pop     ds
        pushf
        cli
        WRR     R_CR,CR_P1RUN
        mov     si,offset mac
        IOR     R_PAR0
        mov     cx,6
sa_w:   lodsb
        out     dx,al
        inc     dx
        loop    sa_w
        WRR     R_CR,CR_START
        popf
        mov     word ptr [bp+F_CX],6
        clc
        ret

;=============================================================================
; Helpers (DS = CS unless noted)
;=============================================================================

; mask our IRQ at the PIC; returns AH = previous state of our bit
irq_off:
        pushf
        cli
        mov     dx,pic_mask
        in      al,dx
        mov     ah,al
        or      al,irq_bit
        out     dx,al
        popf
        and     ah,irq_bit
        ret

; restore our PIC mask bit from AH
irq_restore:
        pushf
        cli
        push    bx
        mov     bl,irq_bit
        not     bl
        mov     dx,pic_mask
        in      al,dx
        and     al,bl
        or      al,ah
        out     dx,al
        pop     bx
        popf
        ret

; DS:SI -> DX port, CX bytes
out_block:
        push    cx
        and     cx,7
        jz      ob_8
ob_1:   lodsb
        out     dx,al
        loop    ob_1
ob_8:   pop     cx
        shr     cx,1
        shr     cx,1
        shr     cx,1
        jz      ob_r
ob_lp:  lodsb
        out     dx,al
        lodsb
        out     dx,al
        lodsb
        out     dx,al
        lodsb
        out     dx,al
        lodsb
        out     dx,al
        lodsb
        out     dx,al
        lodsb
        out     dx,al
        lodsb
        out     dx,al
        loop    ob_lp
ob_r:   ret

; DX port -> ES:DI, CX bytes
in_block:
        push    cx
        and     cx,7
        jz      ib_8
ib_1:   in      al,dx
        stosb
        loop    ib_1
ib_8:   pop     cx
        shr     cx,1
        shr     cx,1
        shr     cx,1
        jz      ib_r
ib_lp:  in      al,dx
        stosb
        in      al,dx
        stosb
        in      al,dx
        stosb
        in      al,dx
        stosb
        in      al,dx
        stosb
        in      al,dx
        stosb
        in      al,dx
        stosb
        in      al,dx
        stosb
        loop    ib_lp
ib_r:   ret

; wait for remote DMA complete, then acknowledge it (preserves CX)
wait_rdc:
        push    cx
        IOR     R_ISR
        xor     cx,cx
wr_lp:  in      al,dx
        test    al,I_RDC
        jnz     wr_ok
        loop    wr_lp
wr_ok:  mov     al,I_RDC
        out     dx,al
        pop     cx
        ret

; remote DMA read: BX = NIC address, CX = count, ES:DI = dest (advanced)
dma_read:
        push    ax
        push    cx
        WRR     R_CR,CR_START
        IOR     R_RBCR0
        mov     al,cl
        out     dx,al
        inc     dx
        mov     al,ch
        out     dx,al
        IOR     R_RSAR0
        mov     al,bl
        out     dx,al
        inc     dx
        mov     al,bh
        out     dx,al
        WRR     R_CR,CR_RREAD
        IOR     R_DATA
        call    in_block
        call    wait_rdc
        pop     cx
        pop     ax
        ret

; read CX bytes from the receive ring at address BX (wraps) into ES:DI
ring_read:
        jcxz    rr_r
        cmp     bx,RX_STOP*256
        jb      rr1
        sub     bx,(RX_STOP-RX_START)*256
rr1:    mov     ax,RX_STOP*256
        sub     ax,bx                   ; bytes until end of ring
        cmp     cx,ax
        jbe     rr_one
        push    cx
        mov     cx,ax
        call    dma_read
        pop     cx
        sub     cx,ax
        mov     bx,RX_START*256
rr_one: call    dma_read
rr_r:   ret

; fill mar[] according to rcv_mode / multicast list
compute_mar:
        push    cs
        pop     es
        mov     di,offset mar
        mov     cx,4
        xor     ax,ax
        cmp     rcv_mode,5
        jb      cm_z
        dec     ax
cm_z:   rep     stosw
        cmp     rcv_mode,4
        jne     cm_r
        mov     cx,mc_count
        jcxz    cm_r
        mov     si,offset mc_list
cm_addr:
        push    cx
        mov     ax,0FFFFh               ; DX:AX = CRC-32 (MSB-first)
        mov     dx,ax
        mov     ch,6
cm_byte:
        mov     bl,[si]
        inc     si
        mov     cl,8
cm_bit: mov     bh,dh
        rol     bh,1                    ; CRC bit 31 -> bit 0
        xor     bh,bl                   ; ^ data bit (LSB first)
        shl     ax,1
        rcl     dx,1
        test    bh,1
        jz      cm_nx
        xor     dx,04C1h
        xor     ax,1DB7h
cm_nx:  shr     bl,1
        dec     cl
        jnz     cm_bit
        dec     ch
        jnz     cm_byte
        mov     cl,10                   ; index = CRC >> 26
        shr     dx,cl
        mov     bx,dx
        mov     cl,bl
        and     cl,7
        mov     al,1
        shl     al,cl
        shr     bx,1
        shr     bx,1
        shr     bx,1
        or      byte ptr mar[bx],al
        pop     cx
        loop    cm_addr
cm_r:   ret

; program MAR + RCR on a running chip
apply_rcv:
        call    compute_mar
        pushf
        cli
        WRR     R_CR,CR_P1RUN
        call    write_mar
        WRR     R_CR,CR_START
        call    write_rcr
        popf
        ret

write_mar:
        mov     si,offset mar
        IOR     R_MAR0
        mov     cx,8
wm_l:   lodsb
        out     dx,al
        inc     dx
        loop    wm_l
        ret

write_rcr:
        mov     bx,rcv_mode
        mov     al,rcr_tab[bx-1]
        IOR     R_RCR
        out     dx,al
        ret

; soft reset; CF = no response.  Sets ax_seen.
; AX88796B: reading 1Fh resets; 1Fh write is HWAKE, so do not write it back.
; Generic NE2000: read then write 1Fh.
chip_reset:
        mov     ax_seen,0
        IOR     R_RESET
        in      al,dx
        mov     ah,al
        IOR     R_DSR
        in      al,dx
        test    al,08h                  ; bit3 always 0 on AX88796B
        jnz     crs_gen
        xor     cx,cx
crs_l1: in      al,dx
        test    al,08h
        jnz     crs_gen
        test    al,10h                  ; D_RDY
        jnz     crs_ax
        loop    crs_l1
        cmp     is_ax,0                 ; known AX that never became ready
        je      crs_gen
        stc
        ret
crs_ax: mov     ax_seen,1
        jmp     short crs_isr
crs_gen:
        cmp     is_ax,0
        jne     crs_isr
        IOR     R_RESET
        mov     al,ah
        out     dx,al
crs_isr:
        IOR     R_ISR
        xor     cx,cx
crs_l:  in      al,dx
        test    al,I_RST
        jnz     crs_ok
        loop    crs_l
        stc
        ret
crs_ok: clc
        ret

; AX88796B: wait for D_RDY (e.g. after loopback mode changes)
ax_ready:
        cmp     is_ax,0
        je      axr_r
        push    cx
        IOR     R_DSR
        xor     cx,cx
axr_l:  in      al,dx
        test    al,10h
        jnz     axr_d
        loop    axr_l
axr_d:  pop     cx
axr_r:  ret

; full initialisation; leaves chip running with IMR = imr_val
chip_init:
        call    chip_reset
        jnc     ci0
        ret
ci0:    WRR     R_CR,CR_STOP
        mov     al,dcr_val              ; byte mode (WTS = 0)
        IOR     R_DCR
        out     dx,al
        WRR     R_RBCR0,0
        WRR     R_RBCR1,0
        WRR     R_RCR,20h               ; monitor while configuring
        WRR     R_TCR,02h               ; internal loopback
        call    ax_ready
        WRR     R_TPSR,TX_PAGE
        WRR     R_PSTART,RX_START
        WRR     R_PSTOP,RX_STOP
        WRR     R_BNRY,RX_START
        WRR     R_ISR,0FFh
        WRR     R_IMR,0
        WRR     R_CR,CR_P1STOP
        mov     si,offset mac
        IOR     R_PAR0
        mov     cx,6
ci_par: lodsb
        out     dx,al
        inc     dx
        loop    ci_par
        mov     al,RX_START+1
        mov     next_pkt,al
        IOR     R_CURR
        out     dx,al
        call    compute_mar
        call    write_mar
        WRR     R_CR,CR_STOP
        cmp     is_ax,0
        je      ci1
        WRR     R_BTCR,30h              ; IRQ push-pull, active high
ci1:    WRR     R_CR,CR_START
        WRR     R_TCR,00h
        call    ax_ready
        call    write_rcr
        WRR     R_ISR,0FFh
        mov     tx_pend,0
        mov     al,imr_val
        IOR     R_IMR
        out     dx,al
        clc
        ret

;=============================================================================
; Transmit.  ES:SI = frame, CX = length (1..1514).  CF on failure.
;=============================================================================
do_send:
        pushf
        cli
        cmp     tx_busy,0
        jne     ds_no
        cmp     in_ovw,0                ; upcall during overflow recovery
        jne     ds_no
        mov     tx_busy,1
        call    irq_off                 ; keep the ISR off the chip
        popf
        push    ax
        jmp     short ds_go
ds_no:  popf
        stc
        ret
ds_go:
        call    tx_wait
        mov     bx,cx                   ; BX = real length
        cmp     cx,ETH_MIN
        jae     ds1
        mov     cx,ETH_MIN              ; CX = padded length
ds1:    WRR     R_CR,CR_START
        WRR     R_ISR,I_RDC
        IOR     R_RBCR0
        mov     al,cl
        out     dx,al
        inc     dx
        mov     al,ch
        out     dx,al
        WRR     R_RSAR0,0
        WRR     R_RSAR1,TX_PAGE
        WRR     R_CR,CR_RWRITE
        IOR     R_DATA
        push    cx
        mov     cx,bx
        push    ds
        push    es
        pop     ds
        call    out_block
        pop     ds
        pop     cx
        mov     ax,cx
        sub     ax,bx
        jz      ds_nopad
        push    cx
        mov     cx,ax
        xor     al,al
ds_pad: out     dx,al
        loop    ds_pad
        pop     cx
ds_nopad:
        call    wait_rdc
        WRR     R_TPSR,TX_PAGE
        IOR     R_TBCR0
        mov     al,cl
        out     dx,al
        inc     dx
        mov     al,ch
        out     dx,al
        WRR     R_CR,CR_XMIT
        mov     tx_pend,1
        INC32   st_pout
        ADD32   st_bout,bx
        pop     ax
        pushf
        cli
        call    irq_restore
        mov     tx_busy,0
        popf
        clc
        ret

; wait for the previous transmit to finish (polled), acknowledge it
tx_wait:
        cmp     tx_pend,0
        je      tw_r
        push    bx
        push    cx
        IOR     R_ISR
        mov     bx,8
        xor     cx,cx
tw_lp:  in      al,dx
        test    al,I_PTX+I_TXE
        jnz     tw_got
        loop    tw_lp
        dec     bx
        jnz     tw_lp
        INC32   st_eout                 ; timed out
        jmp     short tw_ack
tw_got: test    al,I_TXE
        jz      tw_ack
        INC32   st_eout
tw_ack: mov     al,I_PTX+I_TXE
        out     dx,al
        mov     tx_pend,0
        pop     cx
        pop     bx
tw_r:   ret

;=============================================================================
; Hardware interrupt handler
;=============================================================================
irq_handler:
        push    ax
        push    ds
        mov     ax,cs
        mov     ds,ax
        mov     sv_sp,sp
        mov     sv_ss,ss
        mov     ss,ax
        mov     sp,offset isr_top
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    es
        cld
        mov     dx,pic_mask             ; mask ourselves, then EOI
        in      al,dx
        or      al,irq_bit
        out     dx,al
        mov     al,20h
        cmp     on_slave,0
        je      ih_m
        out     0A0h,al
ih_m:   out     20h,al
        mov     in_isr,1
        sti
        call    service
        cli
        mov     in_isr,0
        mov     al,irq_bit
        not     al
        mov     ah,al
        mov     dx,pic_mask
        in      al,dx
        and     al,ah
        out     dx,al
        pop     es
        pop     bp
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        mov     ss,sv_ss
        mov     sp,sv_sp
        pop     ds
        pop     ax
        iret

service:
        WRR     R_IMR,0                 ; drop INT so a later re-arm gives an edge
sv_lp:  IOR    R_ISR
        in      al,dx
        and     al,imr_val
        jz      sv_done
        test    al,I_OVW
        jz      sv_n1
        call    overflow
        jmp     short sv_lp
sv_n1:  test    al,I_PRX+I_RXE
        jz      sv_n2
        push    ax
        and     al,I_PRX+I_RXE
        out     dx,al
        test    al,I_RXE
        jz      sv_rx
        INC32   st_ein
sv_rx:  call    rx_drain
        pop     ax
sv_n2:  test    al,I_CNT
        jz      sv_n3
        push    ax
        IOR     R_CNTR0                 ; reading clears the tallies
        in      al,dx
        inc     dx
        in      al,dx
        inc     dx
        in      al,dx
        WRR     R_ISR,I_CNT
        pop     ax
sv_n3:  test    al,I_RDC
        jz      sv_lp
        WRR     R_ISR,I_RDC
        mov     irq_seen,1
        jmp     short sv_lp
sv_done:
        mov     al,imr_val
        IOR     R_IMR
        out     dx,al
        ret

; DP8390 ring overflow recovery
overflow:
        mov     in_ovw,1
        IOR     R_CR
        in      al,dx
        and     al,04h                  ; TXP
        mov     ah,al
        mov     al,CR_STOP
        out     dx,al
        IOR     R_ISR
        mov     cx,2000                 ; >= 1.6 ms
ov_d:   in      al,dx
        loop    ov_d
        WRR     R_RBCR0,0
        WRR     R_RBCR1,0
        xor     bl,bl
        or      ah,ah
        jz      ov_1
        IOR     R_ISR
        in      al,dx
        test    al,I_PTX+I_TXE
        jnz     ov_1
        inc     bl                      ; must resend
ov_1:   WRR     R_TCR,02h
        call    ax_ready
        WRR     R_CR,CR_START
        push    bx
        call    rx_drain
        pop     bx
        WRR     R_ISR,I_OVW
        WRR     R_TCR,00h
        call    ax_ready
        or      bl,bl
        jz      ov_r
        WRR     R_CR,CR_XMIT
ov_r:   mov     in_ovw,0
        ret

; drain the receive ring
rx_drain:
        WRR     R_CR,CR_P1RUN
        IOR     R_CURR
        in      al,dx
        mov     ah,al
        WRR     R_CR,CR_START
        cmp     ah,next_pkt
        jne     rd_have
        ret
rd_have:
        push    ax
        push    cs
        pop     es
        mov     di,offset hdr
        mov     bh,next_pkt
        xor     bl,bl
        mov     cx,4
        call    ring_read
        pop     ax
        mov     al,hdr+1                ; next packet pointer
        cmp     al,RX_START
        jb      rd_bad
        cmp     al,RX_STOP
        jae     rd_bad
        cmp     al,next_pkt
        je      rd_bad
        mov     cx,word ptr hdr+2
        sub     cx,4
        jb      rd_bad
        cmp     cx,ETH_MAX+4            ; count may include the FCS
        ja      rd_bad
        test    byte ptr hdr,01h
        jz      rd_skip
        cmp     cx,14
        jb      rd_skip
        cmp     cx,ETH_MAX
        jbe     rd_ok
        mov     cx,ETH_MAX
rd_ok:  call    deliver
        jmp     short rd_adv
rd_skip:
        INC32   st_ein
rd_adv: mov     al,hdr+1
        mov     next_pkt,al
        call    set_bnry
        jmp     short rx_drain
rd_bad: INC32   st_ein                  ; corrupt header: resync to CURR
        mov     next_pkt,ah
        call    set_bnry
        ret

set_bnry:
        mov     al,next_pkt
        dec     al
        cmp     al,RX_START
        jae     sb1
        mov     al,RX_STOP-1
sb1:    IOR    R_BNRY
        out     dx,al
        ret

; deliver the frame at next_pkt (length CX) to a matching handle
deliver:
        mov     up_len,cx
        cmp     cx,LA_LEN
        jbe     dl1
        mov     cx,LA_LEN
dl1:    mov     la_cnt,cx
        push    cs
        pop     es
        mov     di,offset lookbuf
        mov     bh,next_pkt
        mov     bl,4
        call    ring_read
        call    find_handle
        or      bx,bx
        jz      dl_drop
        mov     ax,word ptr [bx+H_RECV]
        mov     word ptr up_recv,ax
        mov     ax,word ptr [bx+H_RECV+2]
        mov     word ptr up_recv+2,ax
        call    handle_num
        mov     up_handle,ax
        mov     bx,ax
        mov     cx,up_len
        mov     si,offset lookbuf
        xor     ax,ax
        xor     di,di
        mov     es,di
        call    dword ptr up_recv       ; first upcall: get buffer
        push    cs
        pop     ds
        mov     ax,es
        or      ax,di
        jz      dl_drop
        mov     word ptr up_buf,di
        mov     word ptr up_buf+2,es
        cld
        mov     si,offset lookbuf
        mov     cx,la_cnt
        rep     movsb
        mov     cx,up_len
        sub     cx,la_cnt
        jz      dl_up2
        mov     bh,next_pkt
        mov     bl,4
        add     bx,la_cnt
        call    ring_read
dl_up2: mov     bx,up_handle
        mov     cx,up_len
        lds     si,up_buf
        mov     ax,1
        call    dword ptr cs:up_recv    ; second upcall: data copied
        push    cs
        pop     ds
        cld
        INC32   st_pin
        mov     ax,up_len
        ADD32   st_bin,ax
        ret
dl_drop:
        INC32   st_lost
        ret

; match lookahead type against handles; BX = handle or 0
find_handle:
        push    cs
        pop     es
        mov     bx,offset handles
        mov     dx,MAX_HANDLES
        xor     ax,ax
fh_lp:  cmp     byte ptr [bx+H_USED],0
        je      fh_nx
        mov     cl,[bx+H_TLEN]
        xor     ch,ch
        jcxz    fh_wild
        mov     si,cx
        add     si,12
        cmp     si,la_cnt
        ja      fh_nx
        lea     si,[bx+H_TYPE]
        mov     di,offset lookbuf+12
        repe    cmpsb
        jne     fh_nx
        ret
fh_wild:
        or      ax,ax
        jnz     fh_nx
        mov     ax,bx
fh_nx:  add     bx,HSIZE
        dec     dx
        jnz     fh_lp
        mov     bx,ax
        ret

;=============================================================================
; Unload (called through the packet interrupt).  CF = cannot.
;=============================================================================
do_terminate:
        mov     al,irq_vecno
        mov     ah,35h
        int     21h
        cmp     bx,offset irq_handler
        jne     dt_no
        mov     ax,es
        mov     cx,cs
        cmp     ax,cx
        jne     dt_no
        mov     al,pkt_int
        mov     ah,35h
        int     21h
        cmp     bx,offset pkt_entry
        jne     dt_no
        mov     ax,es
        cmp     ax,cx
        jne     dt_no
        call    irq_off
        WRR     R_IMR,0
        WRR     R_CR,CR_STOP
        WRR     R_ISR,0FFh
        push    ds
        lds     dx,old_irq
        mov     al,cs:irq_vecno
        mov     ah,25h
        int     21h
        pop     ds
        push    ds
        lds     dx,old_pkt
        mov     al,cs:pkt_int
        mov     ah,25h
        int     21h
        pop     ds
        mov     ah,orig_pic
        call    irq_restore
        push    cs
        pop     es
        mov     ah,49h
        int     21h
        clc
        ret
dt_no:  stc
        ret

isr_stack dw 512 dup(0)
isr_top   label word

end_resident label byte

;=============================================================================
; Transient part
;=============================================================================
opt_unload db 0
opt_mac    db 0
new_mac    db 6 dup(0)
argn       db 0
prom       db 32 dup(0)
pkt_vec    dd 0

msg_banner db 'AXPKT 1.0 - AX88796B 8-bit packet driver (PD spec 1.09)',13,10,'$'
msg_usage  db 'usage: AXPKT [-u] [-m xx:xx:xx:xx:xx:xx] [packet_int [irq [io_base]]]',13,10
           db '       defaults 0x60 3 0x300',13,10,'$'
msg_badint db 'packet_int must be 0x60..0x80',13,10,'$'
msg_inuse  db 'a packet driver is already loaded at that interrupt',13,10,'$'
msg_badirq db 'bad irq (2-7, or 2-15 on an AT)',13,10,'$'
msg_badio  db 'bad io_base (0x100-0x3E0, multiple of 0x20)',13,10,'$'
msg_nocard db 'no NE2000/AX88796B found at that io_base',13,10,'$'
msg_noirq  db 'no interrupt received: check SW1 IRQ jumper, EEPROM/BTCR polarity, IRQ conflict',13,10,'$'
msg_badmac db 'invalid station address (zero or multicast); use -m',13,10,'$'
msg_ax     db 'chip: AX88796B, IRQ set push-pull/active-high',13,10,'$'
msg_gen    db 'chip: generic NE2000 (no AX88796B status regs)',13,10,'$'
msg_io     db 'io 0x$'
msg_irq    db ', irq $'
msg_int    db ', int 0x$'
msg_addr   db 13,10,'address $'
msg_crlf   db 13,10,'$'
msg_link   db 'link: $'
msg_nolink db 'down',13,10,'$'
msg_100    db 'up 100 Mb/s $'
msg_10     db 'up 10 Mb/s $'
msg_fdx    db 'full duplex',13,10,'$'
msg_hdx    db 'half duplex',13,10,'$'
msg_sigB   db 'note: EEPROM word 2 = 0 (NE2000 PROM sig ''B''); reprogram to 0x0034',13,10,'$'
msg_nodrv  db 'no packet driver at that interrupt',13,10,'$'
msg_noterm db 'driver refused to unload (vectors hooked by another TSR?)',13,10,'$'
msg_unl    db 'driver unloaded',13,10,'$'

print:  mov     ah,9
        int     21h
        ret

hex_digit:
        and     al,0Fh
        add     al,'0'
        cmp     al,'9'
        jbe     hd1
        add     al,7
hd1:    mov     dl,al
        mov     ah,2
        int     21h
        ret

print_hex8:
        push    ax
        mov     cl,4
        shr     al,cl
        call    hex_digit
        pop     ax
        call    hex_digit
        ret

print_hex16:
        push    ax
        mov     al,ah
        call    print_hex8
        pop     ax
        call    print_hex8
        ret

print_dec:                              ; AX
        xor     cx,cx
        mov     bx,10
pd1:    xor     dx,dx
        div     bx
        push    dx
        inc     cx
        or      ax,ax
        jnz     pd1
pd2:    pop     ax
        add     al,'0'
        mov     dl,al
        mov     ah,2
        int     21h
        loop    pd2
        ret

skip_ws:
        lodsb
        cmp     al,' '
        je      skip_ws
        cmp     al,9
        je      skip_ws
        dec     si
        ret

; AL -> hex value in AL, CF if not hex
hexval: cmp     al,'0'
        jb      hv_bad
        cmp     al,'9'
        jbe     hv_d
        or      al,20h
        cmp     al,'a'
        jb      hv_bad
        cmp     al,'f'
        ja      hv_bad
        sub     al,'a'-10
        clc
        ret
hv_d:   sub     al,'0'
        clc
        ret
hv_bad: stc
        ret

; parse number at DS:SI -> AX; CF on error
parse_num:
        xor     bx,bx
        cmp     byte ptr [si],'0'
        jne     pn_dec
        mov     al,[si+1]
        or      al,20h
        cmp     al,'x'
        jne     pn_dec
        add     si,2
        xor     cx,cx                   ; digit count
pn_hl:  mov     al,[si]
        call    hexval
        jc      pn_end
        inc     si
        inc     cx
        test    bh,0F0h
        jnz     pn_bad
        push    cx
        mov     cl,4
        shl     bx,cl
        pop     cx
        or      bl,al
        jmp     short pn_hl
pn_dec: xor     cx,cx
pn_dl:  mov     al,[si]
        cmp     al,'0'
        jb      pn_end
        cmp     al,'9'
        ja      pn_end
        inc     si
        inc     cx
        sub     al,'0'
        xor     ah,ah
        push    ax
        mov     ax,bx
        mov     dx,10
        mul     dx
        pop     dx
        jc      pn_bad
        add     ax,dx
        jc      pn_bad
        mov     bx,ax
        jmp     short pn_dl
pn_end: jcxz    pn_bad
        mov     al,[si]                 ; must end at a separator
        cmp     al,' '
        je      pn_ok
        cmp     al,9
        je      pn_ok
        cmp     al,13
        jne     pn_bad
pn_ok:  mov     ax,bx
        clc
        ret
pn_bad: stc
        ret

; parse xx:xx:xx:xx:xx:xx into new_mac; CF on error
parse_mac:
        mov     di,offset new_mac
        mov     cx,6
pm_lp:  lodsb
        call    hexval
        jc      pm_bad
        mov     ah,al
        mov     al,[si]
        call    hexval
        jc      pm_one
        inc     si
        push    cx
        mov     cl,4
        shl     ah,cl
        pop     cx
        or      ah,al
pm_one: mov     [di],ah
        inc     di
        dec     cx
        jz      pm_end
        lodsb
        cmp     al,':'
        je      pm_lp
        cmp     al,'-'
        je      pm_lp
pm_bad: stc
        ret
pm_end: mov     al,[si]
        cmp     al,' '
        je      pm_ok
        cmp     al,9
        je      pm_ok
        cmp     al,13
        jne     pm_bad
pm_ok:  clc
        ret

usage:  mov     dx,offset msg_usage
fail:   call    print
        mov     ax,4C01h
        int     21h

parse_args:
        mov     si,81h
        mov     bl,ds:[80h]
        xor     bh,bh
        mov     byte ptr [si+bx],13
pa_lp:  call    skip_ws
        mov     al,[si]
        cmp     al,13
        je      pa_r
        cmp     al,'-'
        je      pa_opt
        cmp     al,'/'
        je      pa_opt
        call    parse_num
        jc      usage
        mov     bl,argn
        inc     argn
        cmp     bl,0
        jne     pa_a1
        or      ah,ah
        jnz     pa_bint
        cmp     al,60h
        jb      pa_bint
        cmp     al,80h
        ja      pa_bint
        mov     pkt_int,al
        jmp     short pa_lp
pa_bint:
        mov     dx,offset msg_badint
        jmp     fail
pa_a1:  cmp     bl,1
        jne     pa_a2
        or      ah,ah
        jnz     pa_birq
        cmp     al,15
        ja      pa_birq
        mov     irq_num,al
        jmp     short pa_lp
pa_birq:
        mov     dx,offset msg_badirq
        jmp     fail
pa_a2:  cmp     bl,2
        jne     usage
        test    ax,1Fh
        jnz     pa_bio
        cmp     ax,100h
        jb      pa_bio
        cmp     ax,3E0h
        ja      pa_bio
        mov     io_base,ax
        jmp     pa_lp
pa_bio: mov     dx,offset msg_badio
        jmp     fail
pa_opt: inc     si
        lodsb
        or      al,20h
        cmp     al,'u'
        jne     pa_o1
        mov     opt_unload,1
        jmp     pa_lp
pa_o1:  cmp     al,'m'
        jne     usage
        call    skip_ws
        call    parse_mac
        jc      pa_bmac
        mov     opt_mac,1
        jmp     pa_lp
pa_bmac:
        mov     dx,offset msg_badmac
        jmp     fail
pa_r:   ret

; ES:BX = vector; ZF if it carries the packet driver signature
check_sig:
        lea     di,[bx+3]
        mov     si,offset pkt_entry+3
        mov     cx,9
        repe    cmpsb
        ret

;--- -u : unload via the driver's own terminate ------------------------------
dummy_recv:
        or      ax,ax
        jnz     dr_r
        xor     di,di
        mov     es,di
dr_r:   retf

dummy_type db 0FFh,0FFh

unload:
        mov     al,pkt_int
        mov     ah,35h
        int     21h
        mov     word ptr pkt_vec,bx
        mov     word ptr pkt_vec+2,es
        call    check_sig
        jz      ul1
        mov     dx,offset msg_nodrv
        jmp     fail
ul1:    mov     ax,0200h+IF_CLASS       ; access_type
        mov     bx,0FFFFh
        xor     dl,dl
        mov     si,offset dummy_type
        mov     cx,2
        push    cs
        pop     es
        mov     di,offset dummy_recv
        pushf
        cli
        call    dword ptr cs:pkt_vec
        push    cs
        pop     ds
        jc      ul_no
        mov     bx,ax
        push    bx
        mov     ah,5                    ; terminate
        pushf
        cli
        call    dword ptr cs:pkt_vec
        push    cs
        pop     ds
        pop     bx
        jnc     ul_ok
        mov     ah,3                    ; release_type
        pushf
        cli
        call    dword ptr cs:pkt_vec
        push    cs
        pop     ds
ul_no:  mov     dx,offset msg_noterm
        jmp     fail
ul_ok:  mov     dx,offset msg_unl
        call    print
        mov     ax,4C00h
        int     21h

;--- install -----------------------------------------------------------------
install:
        cld
        mov     dx,offset msg_banner
        call    print
        call    parse_args
        cmp     opt_unload,0
        je      in0
        jmp     unload
in0:
        ; packet interrupt free?
        mov     al,pkt_int
        mov     ah,35h
        int     21h
        call    check_sig
        jne     in1
        mov     dx,offset msg_inuse
        jmp     fail
in1:
        ; IRQ -> PIC / vector
        mov     ax,0F000h
        mov     es,ax
        mov     al,es:[0FFFEh]
        xor     ah,ah                   ; AH = 1 if AT-class (two PICs)
        cmp     al,0FCh
        je      in_at
        cmp     al,0F8h
        jne     in_xt
in_at:  inc     ah
in_xt:  mov     cl,irq_num
        cmp     cl,2
        jb      in_birq
        or      ah,ah
        jz      in_x1
        cmp     cl,2
        jne     in_a1
        mov     cl,9
in_a1:  cmp     cl,8
        jb      in_mst
        sub     cl,8
        mov     al,1
        shl     al,cl
        mov     irq_bit,al
        mov     pic_mask,0A1h
        mov     on_slave,1
        add     cl,70h
        mov     irq_vecno,cl
        jmp     short in2
in_x1:  cmp     cl,7
        ja      in_birq
in_mst: mov     al,1
        shl     al,cl
        mov     irq_bit,al
        add     cl,8
        mov     irq_vecno,cl
        jmp     short in2
in_birq:
        mov     dx,offset msg_badirq
        jmp     fail
in2:
        ; probe and identify the chip
        mov     is_ax,0
        call    chip_reset
        jc      in_nocard
        WRR     R_CR,CR_STOP
        in      al,dx
        and     al,0F9h
        cmp     al,CR_STOP
        jne     in_nocard
        cmp     ax_seen,0               ; DSR looked like an AX88796B
        je      in_gen
        WRR     R_BTCR,30h              ; confirm: BTCR must read back
        in      al,dx
        and     al,30h
        cmp     al,30h
        jne     in_gen
        mov     is_ax,1
        mov     dcr_val,0
in_gen:
        ; read the station address PROM (32 bytes, each byte doubled)
        mov     al,dcr_val
        IOR     R_DCR
        out     dx,al
        WRR     R_ISR,0FFh
        push    cs
        pop     es
        mov     di,offset prom
        xor     bx,bx
        mov     cx,32
        call    dma_read
        cmp     opt_mac,0
        jne     in_umac
        mov     si,offset prom
        mov     di,offset mac
        mov     cx,6
in_pm:  lodsw
        stosb
        loop    in_pm
        jmp     short in_vmac
in_umac:
        mov     si,offset new_mac
        mov     di,offset mac
        mov     cx,3
        rep     movsw
in_vmac:
        test    mac,1
        jnz     in_badmac
        mov     si,offset mac
        mov     cx,6
        xor     al,al
in_vz:  or      al,[si]
        inc     si
        loop    in_vz
        or      al,al
        jnz     in3
in_badmac:
        mov     dx,offset msg_badmac
        jmp     fail
in_nocard:
        mov     dx,offset msg_nocard
        jmp     fail
in3:
        mov     imr_val,0
        call    chip_init
        jc      in_nocard
        ; hook IRQ
        mov     al,irq_vecno
        mov     ah,35h
        int     21h
        mov     word ptr old_irq,bx
        mov     word ptr old_irq+2,es
        call    irq_off
        mov     orig_pic,ah
        mov     dx,offset irq_handler
        mov     al,irq_vecno
        mov     ah,25h
        int     21h
        xor     ah,ah
        call    irq_restore             ; unmask
        ; interrupt self test: remote read completion (RDC)
        mov     irq_seen,0
        mov     imr_val,I_RDC
        WRR     R_IMR,I_RDC
        push    cs
        pop     es
        mov     di,offset prom
        xor     bx,bx
        mov     cx,2
        WRR     R_CR,CR_START
        IOR     R_RBCR0
        mov     al,cl
        out     dx,al
        inc     dx
        mov     al,ch
        out     dx,al
        WRR     R_RSAR0,0
        WRR     R_RSAR1,0
        WRR     R_CR,CR_RREAD
        IOR     R_DATA
        in      al,dx
        in      al,dx
        mov     ax,40h
        mov     es,ax
        mov     bx,es:[6Ch]
in_wt:  cmp     irq_seen,0
        jne     in_got
        mov     ax,es:[6Ch]
        sub     ax,bx
        cmp     ax,4
        jb      in_wt
in_got: cli
        WRR     R_IMR,0
        WRR     R_ISR,I_RDC
        mov     imr_val,IMR_RUN
        sti
        cmp     irq_seen,0
        jne     in4
        ; failed: undo
        mov     ah,orig_pic
        call    irq_restore
        WRR     R_CR,CR_STOP
        push    ds
        lds     dx,old_irq
        mov     al,cs:irq_vecno
        mov     ah,25h
        int     21h
        pop     ds
        mov     dx,offset msg_noirq
        jmp     fail
in4:    cli
        mov     al,imr_val
        IOR     R_IMR
        out     dx,al
        sti
        ; hook packet interrupt
        mov     al,pkt_int
        mov     ah,35h
        int     21h
        mov     word ptr old_pkt,bx
        mov     word ptr old_pkt+2,es
        mov     dx,offset pkt_entry
        mov     al,pkt_int
        mov     ah,25h
        int     21h
        ; report
        mov     dx,offset msg_ax
        cmp     is_ax,0
        jne     in_r1
        mov     dx,offset msg_gen
in_r1:  call    print
        mov     dx,offset msg_io
        call    print
        mov     ax,io_base
        call    print_hex16
        mov     dx,offset msg_irq
        call    print
        mov     al,irq_num
        xor     ah,ah
        call    print_dec
        mov     dx,offset msg_int
        call    print
        mov     al,pkt_int
        call    print_hex8
        mov     dx,offset msg_addr
        call    print
        mov     si,offset mac
        mov     cx,6
in_ma:  lodsb
        push    cx
        call    print_hex8
        pop     cx
        cmp     cx,1
        je      in_ma1
        mov     dl,':'
        mov     ah,2
        int     21h
in_ma1: loop    in_ma
        mov     dx,offset msg_crlf
        call    print
        cmp     opt_mac,0
        jne     in_lk
        cmp     byte ptr prom+28,'B'
        jne     in_lk
        mov     dx,offset msg_sigB
        call    print
in_lk:  cmp     is_ax,0
        je      in_tsr
        ; wait up to ~5 s for link
        mov     ax,40h
        mov     es,ax
        mov     bx,es:[6Ch]
in_lw:  IOR    R_DSR
        in      al,dx
        test    al,01h
        jnz     in_lu
        mov     ax,es:[6Ch]
        sub     ax,bx
        cmp     ax,91
        jb      in_lw
        mov     dx,offset msg_link
        call    print
        mov     dx,offset msg_nolink
        call    print
        jmp     short in_tsr
in_lu:  push    ax
        mov     dx,offset msg_link
        call    print
        pop     ax
        push    ax
        mov     dx,offset msg_10
        test    al,04h
        jz      in_l1
        mov     dx,offset msg_100
in_l1:  call    print
        pop     ax
        mov     dx,offset msg_hdx
        test    al,02h
        jz      in_l2
        mov     dx,offset msg_fdx
in_l2:  call    print
in_tsr:
        ; free environment and go resident
        mov     es,ds:[2Ch]
        mov     ah,49h
        int     21h
        mov     word ptr ds:[2Ch],0
        mov     dx,offset end_resident+15
        mov     cl,4
        shr     dx,cl
        mov     ax,3100h
        int     21h

_TEXT   ends
        end     start
