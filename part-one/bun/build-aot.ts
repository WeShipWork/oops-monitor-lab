const outfile = Bun.argv[2];
if (!outfile) throw new Error("Pass an absolute output path.");

const result = await Bun.build({
  entrypoints: ["./main.ts"],
  compile: {
    outfile,
    aot: true,
    disallowCodeGenerationFromStrings: "strict",
    functionSource: false,
    autoloadDotenv: false,
    autoloadBunfig: false,
    autoloadTsconfig: false,
    autoloadPackageJson: false,
    trim: {
      remove: [
        "profiler",
        "http3",
        "brotli",
        "web-crypto",
        "ipc",
        "sockets",
        "image",
        "serve",
        "s3",
        "serialize",
        "udp",
        "terminal",
        "cookie",
        "glob",
        "url-pattern",
      ],
      log: true,
    },
  },
});

for (const message of result.logs) console.error(message.message);
if (!result.success) process.exit(1);
