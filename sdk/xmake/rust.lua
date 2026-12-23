-- Some helpers to work with Rust crates.

local json = import("core.base.json", { anonymous = true })
local find_tool = import("lib.detect.find_tool", { anonymous = true })

-- Return a path to the `cargo` binary. Fail if no `cargo` binary is found.
function resolve_cargo(target)
    import("lib.detect.find_tool")

    -- Search cargo in the sdk path.
    local cargo = target:tool("cargo")

    -- If it wasn't found in the sdk, search using `find_tool`.
    if not cargo then
        cargo = find_tool("cargo")
        if cargo then
            cargo = cargo.program
        end
    end

    assert(
        cargo,
        "No `cargo` binary was found. Please install `cargo`: https://doc.rust-lang.org/cargo/getting-started/installation.html"
    )

    return cargo
end

-- Retrieve the metadata for the crate(s) at the given manifest path. If the manifest path
-- points to a crate that lives in a workspace, `carg metadata` will return the metadata of the whole
-- workspace. Use an absolute manifest path to disambiguate the needed crate on the value of
-- metadata['packages'][*]['manifest_path'].
local function crate_metadata(cargo, manifest_path)
    local outdata = os.iorunv(cargo, { "metadata", "--format-version=1", "--manifest-path=" .. manifest_path })
    return json.decode(outdata:trim())
end

local function find_crate_metadata(manifest_path, metadata)
    for _, v in ipairs(metadata["packages"]) do
        if v["manifest_path"] == manifest_path then
            return v
        end
    end
end

function crate_info(cargo, manifest_path)
    local meta = find_crate_metadata(manifest_path, crate_metadata(cargo, manifest_path))
    assert(meta, "No metadata for crate at " .. manifest_path .. " found. Bailing out.")
    assert(
        meta["name"],
        "Invalid Cargo.toml format. Does it have a `[package]` section with a `name = ` for the package?"
    )
    return meta
end

-- Retrieve the name of the crate for the given manifest path. The manifest path must be absolute.
function crate_name(cargo, manifest_path)
    return crate_info(cargo, manifest_path)["name"]
end

-- Retrieve the identifier of the crate for the given manifest path. The manifest path must be absolute.
function crate_id(cargo, manifest_path)
    return crate_info(cargo, manifest_path)["id"]
end

-- Retrieve the dependencies for the given manifest path. The manifest path must be absolute.
function crate_dependencies(cargo, manifest_path)
    local metadata = crate_metadata(cargo, manifest_path)
    local pkg = find_crate_metadata(manifest_path, metadata)
    assert(pkg, "No metadata for crate at " .. manifest_path)

    local packages_by_id = {}
    for _, p in ipairs(metadata["packages"]) do
        packages_by_id[p["id"]] = p
    end

    for _, node in ipairs(metadata["resolve"]["nodes"]) do
        if node["id"] == pkg["id"] then
            local deps = {}
            for _, d in ipairs(node["deps"]) do
                local p = packages_by_id[d["pkg"]]
                table.insert(deps, {
                    package_id = d["pkg"],
                    name = p["name"],
                    extern_name = d["name"],
                    manifest_path = p["manifest_path"],
                })
            end
            return deps
        end
    end
    return {}
end

-- Parse the output of `cargo build --message-format=json`. The resulting table lists the
-- messages grouped by "reason".
function parse_cargo_build_output(messages)
    local grouped = {}

    for line in messages:gmatch("[^\r\n]+") do
        line = line:trim()
        if line:startswith("{") then
            local msg = json.decode(line)
            local reason = msg["reason"]
            if reason and reason ~= json.null then
                grouped[reason] = grouped[reason] or {}
                table.insert(grouped[reason], msg)
            end
        end
    end

    return grouped
end

-- Match the given crate dependencies to the compartments.
function resolve_compartment_deps(crate_deps, deps_compartments)
    local matched_keys = {}

    for _, dep in ipairs(crate_deps) do
        local id = dep["package_id"]
        local manifest = dep["manifest_path"]
        local candidates = { id, manifest, path.directory(manifest), dep["extern_name"], dep["name"] }

        for _, key in ipairs(candidates) do
            local compartment = deps_compartments[key]
            if compartment then
                assert(
                    dep["cheriot_compartment"] == nil or dep["cheriot_compartment"] == compartment,
                    "crate " .. dep["name"] .. " is mapped to more than one compartment!"
                )
                dep["cheriot_compartment"] = compartment
                matched_keys[key] = true
            end
        end
    end

    for key, _ in pairs(deps_compartments) do
        assert(matched_keys[key], "`" .. key .. "` in deps_compartments does not match any dependency of this crate")
    end

    return
end

-- Generate a rustc wrapper that adds `-Zcheriot-compartment=<x>` to the crates mapped to compartments.
-- Returns the path to the wrapper script.
function generate_rustc_wrapper(crates, wrapper_dir, target)
    local function shell_quote(s)
        return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
    end

    local cases = {}

    for _, crate in ipairs(crates) do
        local compartment = crate["cheriot_compartment"]
        if compartment then
            table.insert(
                cases,
                string.format(
                    '    %s)\n        exec "$rustc" "$@" %s\n        ;;',
                    shell_quote(path.directory(crate["manifest_path"])),
                    shell_quote("-Zcheriot-compartment=" .. compartment)
                )
            )
        end
    end
    table.sort(cases)

    local script = table.concat({
        "#!/bin/sh",
        "# Automatically generated by XMake. Do not edit.",
        "# Part of the build for target '" .. target:name() .. "'",
        "# Invoked by cargo as `<wrapper> <rustc> <args...>`.",
        "set -eu",
        'rustc="$1"',
        "shift",
        'case "${CARGO_CRATE_NAME:-}" in',
        '    build_script_*) exec "$rustc" "$@" ;;',
        "esac",
        'case "${CARGO_MANIFEST_DIR:-}" in',
        table.concat(cases, "\n"),
        "    *)",
        '        exec "$rustc" "$@"',
        "        ;;",
        "esac",
        "",
    }, "\n")

    local wrapper = path.join(wrapper_dir, "rustc_wrapper-" .. hash.strhash32(script) .. ".sh")
    if not os.isfile(wrapper) then
        io.writefile(wrapper, script)
        os.vrunv("chmod", { "+x", wrapper })
    end
    return wrapper
end

-- Extract the code objects of an rlib, skipping its metadata members. Re-extract only when the rlib
-- changed: the file name's hash stays the same across rebuilds, and fresh objects would force a relink.
local function unpack_rlib(ar, rlib, outdir)
    local stamp = path.join(outdir, ".stamp")
    if not os.isfile(stamp) or os.mtime(stamp) < os.mtime(rlib) then
        os.tryrm(outdir)
        os.mkdir(outdir)
        os.vrunv(ar, { "x", "--output=" .. outdir, rlib })
        io.writefile(stamp, rlib)
    end
    return os.files(path.join(outdir, "*.rcgu.o"))
end

-- Collect what to link for `target_crate`: the unpacked objects of its own rlib, plus the rlibs of
-- its dependencies, minus crates that belong to another compartment.
function resolve_build_objfiles(target_crate, deps, info, ar, unpack_dir)
    local target_compartment = target_crate["cheriot_compartment"]

    local other_compartment_ids = {}
    for _, dep in ipairs(deps) do
        local compartment = dep["cheriot_compartment"]
        if compartment and compartment ~= target_compartment then
            other_compartment_ids[dep["package_id"]] = true
        end
    end

    local objs, rlibs = {}, {}
    for _, artifact in ipairs(info["compiler-artifact"] or {}) do
        local id = artifact["package_id"]
        if not other_compartment_ids[id] then
            for _, file in ipairs(artifact["filenames"]) do
                if file:endswith(".rlib") then
                    if id == target_crate["package_id"] then
                        table.join2(objs, unpack_rlib(ar, file, path.join(unpack_dir, path.basename(file))))
                    else
                        table.insert(rlibs, file)
                    end
                end
            end
        end
    end
    assert(#objs > 0, "no objects found for " .. target_crate["package_id"])

    return table.join(objs, rlibs)
end

-- Collect what to link for Rust's standard library.
function resolve_std_objfiles(crates, rc)
    local rustc = type(rc) == "string" and rc or rc:program()
    local rust_target = "riscv32cheriot-unknown-cheriotrtos"
    local libdir = os.iorunv(rustc, { "--print", "target-libdir", "--target=" .. rust_target }):trim()

    local objs = {}
    for name, wanted in pairs(crates) do
        if wanted then
            local matches = os.files(path.join(libdir, "lib" .. name .. "-*.rlib"))
            assert(
                #matches == 1,
                "expected exactly one rlib for `" .. name .. "` in " .. libdir .. ", found " .. #matches
            )
            table.insert(objs, matches[1])
        end
    end
    return objs
end
