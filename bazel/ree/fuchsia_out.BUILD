filegroup(
    name = "all",
    srcs = glob([
        "*",
        "exe.unstripped/**",
        "linux_arm64/*",
        "package/**",
        "provision/**",
    ]),
    visibility = ["//visibility:public"],
)

filegroup(
    name = "ROOT",
    srcs = ["finalize_manifests.d"],
    visibility = ["//visibility:public"],
)
