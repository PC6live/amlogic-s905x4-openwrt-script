import re, pathlib
NEW = pathlib.Path.home()/"s905x4-kernel/linux-6.18.59"
def rd(p): return p.read_text()
def wr(p,s): p.write_text(s)
def sub1(s, old, new, label):
    n=s.count(old); assert n==1, f"{label}: found {n}"; return s.replace(old,new)

# ---- clk-mpll.c : scope to mpll_set_rate ----
p=NEW/"drivers/clk/meson/clk-mpll.c"; s=rd(p)
if "spin_lock_irqsave(mpll->lock" not in s:
    m=re.search(r"static int mpll_set_rate\(.*?\n}\n", s, re.DOTALL)
    assert m, "mpll_set_rate not found"
    fn=m.group(0)
    fn=sub1(fn,"\tunsigned int sdm, n2;\n","\tunsigned int sdm, n2;\n\tunsigned long flags = 0;\n","flags")
    fn=sub1(fn,"\tparams_from_rate(rate, parent_rate, &sdm, &n2, mpll->flags);\n",
        "\tparams_from_rate(rate, parent_rate, &sdm, &n2, mpll->flags);\n\n"
        "\tif (mpll->lock)\n\t\tspin_lock_irqsave(mpll->lock, flags);\n\telse\n\t\t__acquire(mpll->lock);\n","acquire")
    fn=sub1(fn,"\tmeson_parm_write(clk->map, &mpll->n2, n2);\n",
        "\tmeson_parm_write(clk->map, &mpll->n2, n2);\n\n"
        "\tif (mpll->lock)\n\t\tspin_unlock_irqrestore(mpll->lock, flags);\n\telse\n\t\t__release(mpll->lock);\n","release")
    s=s[:m.start()]+fn+s[m.end():]
    wr(p,s)
print("OK clk-mpll.c")

# ---- sc2.c / sc2_clk_regmap.c import ns ----
for fn in ["sc2.c","sc2_clk_regmap.c"]:
    p=NEW/"drivers/clk/meson"/fn; s=rd(p)
    if 'MODULE_IMPORT_NS("CLK_MESON");' not in s:
        s=sub1(s,'MODULE_LICENSE("GPL v2");','MODULE_LICENSE("GPL v2");\nMODULE_IMPORT_NS("CLK_MESON");',fn)
        wr(p,s)
    print("OK "+fn)

# ---- clk Kconfig/Makefile ----
p=NEW/"drivers/clk/meson/Kconfig"; s=rd(p)
if "config COMMON_CLK_SC2" not in s:
    blk=('config COMMON_CLK_SC2\n\ttristate "SC2 SoC clock controllers support"\n\tdepends on ARM64\n'
         '\tdefault ARCH_MESON\n\tselect COMMON_CLK_MESON_REGMAP\n\tselect COMMON_CLK_MESON_DUALDIV\n'
         '\tselect COMMON_CLK_MESON_MPLL\n\tselect COMMON_CLK_MESON_PLL\n\tselect COMMON_CLK_MESON_CPU_DYNDIV\n'
         '\tselect COMMON_CLK_MESON_VID_PLL_DIV\n\thelp\n\t  Support for the clock controller on Amlogic S905X4 devices,\n'
         '\t  aka sc2. Say Y if you want peripherals to work.\n\n')
    s=sub1(s,"endmenu",blk+"endmenu","clk Kconfig"); wr(p,s)
p=NEW/"drivers/clk/meson/Makefile"; s=rd(p)
if "CONFIG_COMMON_CLK_SC2" not in s:
    s=sub1(s,"obj-$(CONFIG_COMMON_CLK_S4_PERIPHERALS) += s4-peripherals.o",
        "obj-$(CONFIG_COMMON_CLK_S4_PERIPHERALS) += s4-peripherals.o\nobj-$(CONFIG_COMMON_CLK_SC2) += sc2.o sc2_clk_regmap.o","clk Makefile"); wr(p,s)
print("OK clk Kconfig/Makefile")

# ---- pinctrl Kconfig/Makefile ----
p=NEW/"drivers/pinctrl/meson/Kconfig"; s=rd(p)
if "config PINCTRL_MESON_SC2" not in s:
    blk=('config PINCTRL_MESON_SC2\n\ttristate "Meson sc2 Soc pinctrl driver"\n\tdepends on ARM64\n'
         '\tselect PINCTRL_MESON_AXG_PMX\n\tdefault ARCH_MESON\n\n')
    s=sub1(s,"\nendif","\n"+blk+"endif","pinctrl Kconfig"); wr(p,s)
p=NEW/"drivers/pinctrl/meson/Makefile"; s=rd(p)
if "CONFIG_PINCTRL_MESON_SC2" not in s:
    s=sub1(s,"obj-$(CONFIG_PINCTRL_AMLOGIC_T7) += pinctrl-amlogic-t7.o",
        "obj-$(CONFIG_PINCTRL_AMLOGIC_T7) += pinctrl-amlogic-t7.o\nobj-$(CONFIG_PINCTRL_MESON_SC2) += pinctrl-meson-sc2.o","pinctrl Makefile"); wr(p,s)
print("OK pinctrl Kconfig/Makefile")

# ---- dts Makefile ----
p=NEW/"arch/arm64/boot/dts/amlogic/Makefile"; s=rd(p)
if "meson-sc2-s905x4-gbit.dtb" not in s:
    add=("dtb-$(CONFIG_ARCH_MESON) += meson-sc2-s905x4-ah212.dtb\n"
         "dtb-$(CONFIG_ARCH_MESON) += meson-sc2-s905x4-gbit.dtb\n"
         "dtb-$(CONFIG_ARCH_MESON) += meson-sc2-s905x4-hk1-rbox-x4.dtb\n")
    s=sub1(s,"dtb-$(CONFIG_ARCH_MESON) += meson-sm1-x96-air.dtb\n",
        "dtb-$(CONFIG_ARCH_MESON) += meson-sm1-x96-air.dtb\n"+add,"dts Makefile"); wr(p,s)
print("OK dts Makefile")
print("REMAINING_PATCHES_APPLIED")
