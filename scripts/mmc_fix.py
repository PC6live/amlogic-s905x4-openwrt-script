import re, pathlib
p = pathlib.Path.home()/"s905x4-kernel/linux-6.18.59/drivers/mmc/host/meson-gx-mmc.c"
s = p.read_text()
if "clk_set_rate(clk, 24000000)" not in s:
    # 1. core 24MHz clkin0 init in mux-parent loop
    pat = re.compile(r"(\t\tmux_parent_names\[i\] = __clk_get_name\(clk\);\n)(\t}\n)")
    s, n = pat.subn(r"\1\t\tif (i == 0)\n\t\t\tret = clk_set_rate(clk, 24000000); /* SC2/S4: need 24MHz clkin0 init (from 4.9.180) */\n\t\tif (ret)\n\t\t\treturn ret;\n\2", s, count=1)
    assert n==1, f"24MHz insert: {n}"
    # 2. CMD_CFG_ERROR in start_cmd
    old="\tcmd_cfg |= CMD_CFG_OWNER;  /* owned by CPU */\n"
    assert s.count(old)==1, "CMD_CFG_OWNER anchor"
    s=s.replace(old, old+"\tcmd_cfg |= CMD_CFG_ERROR; /* stop in case of error */\n")
    # 3. s4-mmc compatible (parity with devmfc; SC2 uses axg-mmc)
    m=re.search(r"\t\{ \.compatible = \"amlogic,meson-axg-mmc\",.*?\},\n", s)
    assert m, "axg-mmc match line"
    s=s[:m.end()]+"\t{ .compatible = \"amlogic,meson-s4-mmc\",\t.data = &meson_axg_data },\n"+s[m.end():]
    p.write_text(s)
    print("MMC_907_FIX_APPLIED")
else:
    print("MMC_FIX_ALREADY_PRESENT")
