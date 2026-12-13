# Joined variable names can pass the 255-byte filename limit (a whole dataset of ICON's runs to kilobytes)
_filename(url, variables) = "$(length(variables) > 64 ? string(hash(variables); base = 62) : variables)_$(basename(url))"
_filename(url) = basename(url)

function _download_file(url, dataset, args...; dir=joinpath(_data_cache_path(), dataset), update=false)
    mkpath(dir)
    output = joinpath(dir, _filename(url, args...))
    if !isfile(output) || update
        @debug "Downloading $(url) to $(output)"
        tmp = Downloads.download(url, tempname(dir))
        mv(tmp, output; force = true)
    end
    return output
end

function _build_request_url(dataset, variable, start_time, stop_time; format="cdf")
    start_str = _format_time(start_time)
    stop_str = _format_time(stop_time)
    return "$(SP_ENDPOINT)/$(dataset)/data/$(start_str),$(stop_str)/$(variable)?format=$(format)"
end

function _build_request_url(dataset, start_time, stop_time)
    start_str = _format_time(start_time)
    # The API range is closed; subtract the 1 s resolution so a file starting at `stop_time` is excluded
    stop_str = _format_time(stop_time - Second(1))
    return "$(SP_ENDPOINT)/$(dataset)/orig_data/$(start_str),$(stop_str)/"
end


const _FileDescription = @NamedTuple{url::String, mime::String, start::DateTime, stop::DateTime}

# Typed schema so parsing infers concretely
struct _CDASFileDesc
    Name::String
    MimeType::String
    StartTime::String
    EndTime::String
end

struct _CDASFileResponse
    FileDescription::Union{Vector{_CDASFileDesc}, Nothing}
    Error::Union{Vector{String}, Nothing}
end

function _parse_file_descriptions(body)
    r = JSON.parse(body, _CDASFileResponse)
    if !isnothing(r.FileDescription)
        return _FileDescription[
            (; url = d.Name, mime = d.MimeType, start = _parse_cdas_time(d.StartTime), stop = _parse_cdas_time(d.EndTime))
            for d in r.FileDescription
        ]
    end
    errors = something(r.Error, String[])
    isempty(errors) || first(errors) == "No data available." || error("CDAWeb: ", join(errors, "; "))
    return _FileDescription[]
end

# No data is 200 with `{}`, or 404 with `"Error": ["No data available."]`; other errors' bodies may be HTML
function _get_file_descriptions(url::String)
    @debug "Requesting data from CDAWeb: $(url)"
    response::HTTP.Response = try
        _http_get(url)
    catch e
        e isa HTTP.StatusError && e.status == 404 || rethrow()
        (e::HTTP.StatusError).response
    end
    return _parse_file_descriptions(response.body::Vector{UInt8})
end

_parse_cdas_time(s) = DateTime(chopsuffix(s, "Z"))

# CDFDatasets reads only CDF, yet some datasets' original files are not (ICON's are NetCDF); CDAWeb's
# subsetting service serves any dataset as CDF. Found on listing, before downloading, and remembered.
struct _NotCDF <: Exception
    dataset::String
end
const _NOT_CDF = Set{String}()

Base.showerror(io::IO, e::_NotCDF) = print(io, e.dataset, "'s original files are not CDF; ",
    "CDAWeb.Dataset(", repr(e.dataset), ")[var](t0, t1) fetches them as CDF through CDAWeb's subsetting service")

"""Fetch files from API, download them, and add to cache."""
function _fetch_and_cache_files!(t0, t1, args...; disable_cache=false, kw...)
    descs = _get_file_descriptions(_build_request_url(args..., t0, t1; kw...))
    if length(args) == 1 && any(d -> d.mime != "application/x-cdf", descs)
        lock(() -> push!(_NOT_CDF, only(args)), _METADATA_LOCK)
        throw(_NotCDF(only(args)))
    end
    file_paths = [_download_file(d.url, args...) for d in descs]
    disable_cache || isempty(file_paths) ||
        _add_files_to_cache!(t0, t1, [(d.start, d.stop) for d in descs], file_paths, args...)
    return file_paths
end

"""Find cached files and missing time ranges using SQL query (for orig=true)."""
function find_cached_and_missing(dataset, start_time, stop_time; kw...)
    # Check coverage and collect files
    current_time = start_time
    cached_files = String[]

    for (entry_start, entry_end, path) in _query(start_time, stop_time, dataset)
        # A non-CDF file, cached before `_NotCDF` existed, counts as missing so the listing finds it out
        (!isfile(path) || !endswith(path, ".cdf")) && return cached_files, [(start_time, stop_time)]
        if entry_start > current_time
            # Gap found - need to fetch missing range
            return cached_files, [(start_time, stop_time)]
        end
        push!(cached_files, path)
        current_time = max(current_time, entry_end)

        if current_time >= stop_time
            # Full coverage achieved
            return cached_files, Tuple{DateTime,DateTime}[]
        end
    end

    # Gap at the end - need to fetch entire range
    return cached_files, [(start_time, stop_time)]
end

"""Find cached files and missing time ranges using fragment-based caching and SQL (for orig=false)."""
function find_cached_and_missing(dataset, variable, start_time, stop_time; fragment_period::Period=Hour(24))
    # Split time range into fixed-duration fragments with aligned boundaries for consistent caching
    fragments = IntervalRange(floor(start_time, fragment_period), ceil(stop_time, fragment_period), fragment_period)

    # A deleted file leaves a gap, so its fragments are refetched
    entries = filter(e -> isfile(e[3]), _query(start_time, stop_time, dataset, variable))

    cached_files = Set{String}()
    missings = Tuple{DateTime,DateTime}[]

    # Check coverage for each fragment
    entry_idx = 1
    for (frag_start, frag_stop) in fragments
        current_time = frag_start
        fragment_covered = false

        # Find entries that overlap with this fragment
        while entry_idx <= length(entries)
            entry_start, entry_end, path = entries[entry_idx]

            # Skip entries that end before fragment starts
            if entry_end < frag_start
                entry_idx += 1
                continue
            end

            # Stop if entry starts after fragment ends
            entry_start >= frag_stop && break
            # Check for gap
            entry_start > current_time && break

            push!(cached_files, path)
            current_time = max(current_time, entry_end)
            if current_time >= frag_stop
                fragment_covered = true
                break
            end
            entry_idx += 1
        end
        fragment_covered && continue
        # Contiguous missing fragments merge, to be fetched in one request
        if !isempty(missings) && last(missings[end]) == frag_start
            missings[end] = (first(missings[end]), frag_stop)
        else
            push!(missings, (frag_start, frag_stop))
        end
    end

    return collect(cached_files), missings
end

"""
    get_data_files(dataset, t0, t1; kw...)

Get original data file paths for a dataset within time range (t0, t1). 

If files are not available in cache, they will be fetched and cached.
"""
get_data_files(dataset, t0, t1; kw...) = _get_data_files(t0, t1, dataset; kw...)

"""
    get_data_files(dataset, variables, t0, t1; fragment_period = Hour(24), kw...)

Get processed data file paths for a dataset + variables within time range (t0, t1). 

`variables` is a name or a collection of names, fetched together into the same files.

Note: usually this is slower than the original files due to CDAWeb's web service processing overhead.
"""
function get_data_files(dataset, variables, t0, t1; fragment_period=Hour(24), kw...)
    return _get_data_files(t0, t1, dataset, _join_vars(variables); find_options=(; fragment_period), kw...)
end

function _get_data_files(start_time, stop_time, dataset, args...; disable_cache=false, find_options=(;), kw...)
    dataset = any(islowercase, dataset) ? uppercase(dataset) : dataset
    isempty(args) && lock(() -> dataset in _NOT_CDF, _METADATA_LOCK) && throw(_NotCDF(dataset))
    if disable_cache
        return _fetch_and_cache_files!(start_time, stop_time, dataset, args...; disable_cache, kw...)
    end
    cached_files, missing_ranges = find_cached_and_missing(dataset, args..., start_time, stop_time; find_options...)

    return if !isempty(missing_ranges)
        # Fetch missing time ranges
        all_files = mapreduce(vcat, missing_ranges; init=cached_files) do (range_start, range_stop)
            @debug "Fetching missing range: $(range_start) to $(range_stop)"
            _fetch_and_cache_files!(range_start, range_stop, dataset, args...; kw...)
        end
        sort!(unique!(all_files))
    else
        sort!(unique!(cached_files))
    end
end
