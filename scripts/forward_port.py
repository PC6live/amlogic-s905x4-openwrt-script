import re, sys, pathlib
OLD = pathlib.Path.home()/"s905x4-kernel/lss717-linux-6.6"
NEW = pathlib.Path.home()/"s905x4-kernel/linux-6.18.59"
def rd(p): return p.read_text()
def wr(p,s): p.write_text(s)
def sub1(s, old, new, label):
    n = s.count(old)
    assert n==1, f"{label}: expected 1 occurrence, found {n}"
    return s.replace(old, new)

# ---------- 1. clk-pll.c : includes + secure PLL ops ----------
pll = rd(NEW/"drivers/clk/meson/clk-pll.c")
old_pll = rd(OLD/"drivers/clk/meson/clk-pll.c")
start = old_pll.index("static int __meson_secure_clk_pll_set_rate")
end_marker = "EXPORT_SYMBOL_GPL(meson_secure_clk_pll_ops);"
end = old_pll.index(end_marker)+len(end_marker)
block = old_pll[start:end]
block = block.replace(end_marker, 'EXPORT_SYMBOL_NS_GPL(meson_secure_clk_pll_ops, "CLK_MESON");')
pll = sub1(pll, "#include <linux/clk-provider.h>", "#include <linux/arm-smccc.h>\n#include <linux/clk-provider.h>", "pll arm-smccc include")
pll = sub1(pll, '#include "clk-pll.h"', '#include "clk-pll.h"\n#include "clk-secure.h"', "pll clk-secure include")
pll = sub1(pll, 'MODULE_DESCRIPTION("Amlogic PLL driver");', block+"\n\n"+'MODULE_DESCRIPTION("Amlogic PLL driver");', "pll secure block insert")
wr(NEW/"drivers/clk/meson/clk-pll.c", pll)
print("OK clk-pll.c")

# ---------- 2. clk-mpll.h : .lock field ----------
mpll_h = rd(NEW/"drivers/clk/meson/clk-mpll.h")
if "#include <linux/spinlock.h>" not in mpll_h:
    mpll_h = sub1(mpll_h, "#include", "#include <linux/spinlock.h>\n#include", "mpll.h spinlock include")
mpll_h = sub1(mpll_h, "\tunsigned int init_count;\n", "\tunsigned int init_count;\n\tspinlock_t *lock;\n", "mpll.h lock field")
wr(NEW/"drivers/clk/meson/clk-mpll.h", mpll_h)
print("OK clk-mpll.h")

# ---------- 3. clk-mpll.c : locking in mpll_set_rate ----------
mpll_c = rd(NEW/"drivers/clk/meson/clk-mpll.c")
mpll_c = sub1(mpll_c, "\tunsigned int sdm, n2;\n", "\tunsigned int sdm, n2;\n\tunsigned long flags = 0;\n", "mpll.c flags decl")
mpll_c = sub1(mpll_c, "\tparams_from_rate(rate, parent_rate, &sdm, &n2, mpll->flags);\n",
    "\tparams_from_rate(rate, parent_rate, &sdm, &n2, mpll->flags);\n\n"
    "\tif (mpll->lock)\n\t\tspin_lock_irqsave(mpll->lock, flags);\n\telse\n\t\t__acquire(mpll->lock);\n",
    "mpll.c lock acquire")
mpll_c = sub1(mpll_c, "\tmeson_parm_write(clk->map, &mpll->n2, n2);\n",
    "\tmeson_parm_write(clk->map, &mpll->n2, n2);\n\n"
    "\tif (mpll->lock)\n\t\tspin_unlock_irqrestore(mpll->lock, flags);\n\telse\n\t\t__release(mpll->lock);\n",
    "mpll.c lock release")
wr(NEW/"drivers/clk/meson/clk-mpll.c", mpll_c)
print("OK clk-mpll.c")

# ---------- 4. sc2.c / sc2_clk_regmap.c : MODULE_IMPORT_NS ----------
for fn in ["sc2.c","sc2_clk_regmap.c"]:
    p = NEW/"drivers/clk/meson"/fn
    s = rd(p)
    if 'MODULE_IMPORT_NS("CLK_MESON");' not in s:
        s = sub1(s, 'MODULE_LICENSE("GPL v2");', 'MODULE_LICENSE("GPL v2");\nMODULE_IMPORT_NS("CLK_MESON");', fn+" import ns")
        wr(p,s)
    print("OK "+fn)

# ---------- 5. clk Kconfig + Makefile ----------
kc = rd(NEW/"drivers/clk/meson/Kconfig")
sc2_kc = '''config COMMON_CLK_SC2
	tristate "SC2 SoC clock controllers support"
	depends on ARM64
	default ARCH_MESON
	select COMMON_CLK_MESON_REGMAP
	select COMMON_CLK_MESON_DUALDIV
	select COMMON_CLK_MESON_MPLL
	select COMMON_CLK_MESON_PLL
	select COMMON_CLK_MESON_CPU_DYNDIV
	select COMMON_CLK_MESON_VID_PLL_DIV
	help
	  Support for the clock controller on Amlogic S905X4 devices,
	  aka sc2. Say Y if you want peripherals to work.

'''
kc = sub1(kc, "endmenu", sc2_kc+"endmenu", "clk Kconfig endmenu")
wr(NEW/"drivers/clk/meson/Kconfig", kc)
km = rd(NEW/"drivers/clk/meson/Makefile")
km = sub1(km, "obj-$(CONFIG_COMMON_CLK_S4_PERIPHERALS) += s4-peripherals.o",
    "obj-$(CONFIG_COMMON_CLK_S4_PERIPHERALS) += s4-peripherals.o\nobj-$(CONFIG_COMMON_CLK_SC2) += sc2.o sc2_clk_regmap.o", "clk Makefile sc2")
wr(NEW/"drivers/clk/meson/Makefile", km)
print("OK clk Kconfig/Makefile")

# ---------- 6. pinctrl Kconfig + Makefile ----------
pc = rd(NEW/"drivers/pinctrl/meson/Kconfig")
sc2_pc = '''config PINCTRL_MESON_SC2
	tristate "Meson sc2 Soc pinctrl driver"
	depends on ARM64
	select PINCTRL_MESON_AXG_PMX
	default ARCH_MESON

'''
pc = sub1(pc, "\nendif", "\n"+sc2_pc+"endif", "pinctrl Kconfig endif")
wr(NEW/"drivers/pinctrl/meson/Kconfig", pc)
pm = rd(NEW/"drivers/pinctrl/meson/Makefile")
pm = sub1(pm, "obj-$(CONFIG_PINCTRL_AMLOGIC_T7) += pinctrl-amlogic-t7.o",
    "obj-$(CONFIG_PINCTRL_AMLOGIC_T7) += pinctrl-amlogic-t7.o\nobj-$(CONFIG_PINCTRL_MESON_SC2) += pinctrl-meson-sc2.o", "pinctrl Makefile sc2")
wr(NEW/"drivers/pinctrl/meson/Makefile", pm)
print("OK pinctrl Kconfig/Makefile")

# ---------- 7. dts Makefile ----------
dm = rd(NEW/"arch/arm64/boot/dts/amlogic/Makefile")
sc2_dts = ("dtb-$(CONFIG_ARCH_MESON) += meson-sc2-s905x4-ah212.dtb\n"
           "dtb-$(CONFIG_ARCH_MESON) += meson-sc2-s905x4-gbit.dtb\n"
           "dtb-$(CONFIG_ARCH_MESON) += meson-sc2-s905x4-hk1-rbox-x4.dtb\n")
dm = sub1(dm, "dtb-$(CONFIG_ARCH_MESON) += meson-sm1-x96-air.dtb\n",
    "dtb-$(CONFIG_ARCH_MESON) += meson-sm1-x96-air.dtb\n"+sc2_dts, "dts Makefile sc2")
wr(NEW/"arch/arm64/boot/dts/amlogic/Makefile", dm)
print("OK dts Makefile")
print("ALL_PATCHES_APPLIED")
