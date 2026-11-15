/*
 * Spark：重新发送 HP 散热/性能档位，把 SoC PL1 功耗上限恢复到 ~80 W。
 *
 * HP 固件在持续负载下会把 PL1 从 ~80 W 线性降到 45 W（GPU 随之降频，见 NVIDIA open-gpu-kernel-modules #1521）；
 * 重新发送一次 HP WMI 0x4C "thermal profile"（\_SB.WMID.STPS 做的 EC 写入）就会让 PL1 回到 ~80 W。
 * 固件自带的 STPS 在 Linux 下用不了：它先调用的 \_SB.FFA0.RBUF 在 64 字节缓冲区里建了一个越界字段
 * (CreateField(BUFF, 0xD0, 0x190) = 608 位 > 512 位)，ACPICA 直接 AE_AML_BUFFER_LIMIT 中止。
 * 这里复刻 STPS 的 EC 邮箱流程，读取用去掉越界字段的 RBUF 副本（返回的仍是整个 64 字节缓冲区）。
 *
 * 用法：经 configfs 加载本表 → 表末尾的模块级代码执行一次 → 卸载（rmdir）。不改 DSDT，不常驻。
 * 档位（WMI → EC）：0→1, 1(性能)→0, 2→2, 3→3, 4→5, 5(开机默认)→8。下面用 SPRK_EC 指定 EC 值。
 */
DefinitionBlock ("", "SSDT", 2, "SPARK ", "HPTPS   ", 0x00000001)
{
    External (\_SB.FFA0, DeviceObj)
    External (\_SB.FFA0.FFAC, FieldUnitObj)
    External (\_SB.FFA0.ECMU, MutexObj)
    External (\_SB.FFA0.AVAL, MethodObj)
    External (\_SB.FFA0.ERST, MethodObj)
    External (\_SB.FFA0.SBUF, MethodObj)

    Scope (\_SB.FFA0)
    {
        /* RBUF 的副本：去掉了越界的 DATA 字段，其余与固件完全一致 */
        Method (SPRB, 4, Serialized)
        {
            If ((AVAL () == One))
            {
                ERST ()
                Local0 = Acquire (ECMU, 0xFFFF)
                Name (BUFF, Buffer (0x40){})
                CreateQWordField (BUFF, Zero, BFX0)
                CreateQWordField (BUFF, 0x08, BFX1)
                CreateField (BUFF, 0x80, 0x80, BX23)
                CreateByteField (BUFF, 0x20, CMDD)
                CreateDWordField (BUFF, 0x21, ADDR)
                CreateByteField (BUFF, 0x25, DLEN)
                Local1 = Zero
                While (One)
                {
                    If ((Local1 == 0x02))
                    {
                        Release (ECMU)
                        Break
                    }

                    BFX0 = Zero
                    BFX1 = Zero
                    BX23 = Arg0
                    CMDD = Arg1
                    ADDR = Arg2
                    DLEN = Arg3
                    BUFF = FFAC = BUFF
                    If ((BFX0 != Zero))
                    {
                        Sleep (One)
                        Local1 += One
                    }
                    Else
                    {
                        Release (ECMU)
                        Break
                    }
                }

                Return (BUFF)
            }

            Return (Zero)
        }

        /* STPS 的 EC 邮箱写入：0x602 = 0x95（子命令），0x603 = 档位，0x600 = 0x0E（执行），完成后清掉状态 */
        Method (SPRK, 1, Serialized)
        {
            Name (BUFF, Buffer (0x40){})
            BUFF = SPRB (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x13, 0x06000601, One)
            CreateByteField (BUFF, 0x20, DATA)
            If (((DATA == 0xFA) || (DATA == Zero)))
            {
                SBUF (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x12, 0x06000602, One, 0x95)
                SBUF (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x12, 0x06000603, One, Arg0)
                SBUF (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x12, 0x06000600, One, 0x0E)
                Sleep (0x0A)
                BUFF = SPRB (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x13, 0x06000600, One)
                CreateByteField (BUFF, 0x20, CMD0)
                If ((CMD0 == Zero))
                {
                    Sleep (0x0A)
                    BUFF = SPRB (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x13, 0x06000601, One)
                    CreateByteField (BUFF, 0x20, CDST)
                    If ((CDST == 0xFA))
                    {
                        SBUF (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x12, 0x06000601, One, Zero)
                        SBUF (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x12, 0x06000602, One, Zero)
                        SBUF (ToUUID ("884a63a0-3285-4120-83aa-eec008a0a546"), 0x12, 0x06000603, One, Zero)
                    }
                }
            }
        }
    }

    /* 模块级代码：加载时执行一次。EC 0 = 性能档位（WMI 1） */
    \_SB.FFA0.SPRK (Zero)
}
