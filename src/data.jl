const _CDAS_TIME_FORMAT = dateformat"yyyymmddTHHMMSS\Z"
_format_time(time) = Dates.format(time, _CDAS_TIME_FORMAT)
_format_time(time::AbstractString) = _format_time(DateTime(time))

# https://github.com/SciQLop/PyISTP/blob/main/pyistp/_impl.py#L16

function _get_data(dataset, var, start_time, stop_time; master_attributes = false, open_kw = (;), kw...)
    file_paths = get_data_files(dataset, var, start_time, stop_time; kw...)

    # Handle case where no data files are available (e.g., 404 error)
    if isempty(file_paths)
        @warn "No data available for $(dataset)/$(var) in range $(start_time) to $(stop_time). Returning empty Variable from master CDF."
        master_cdf = _master_cdf(dataset)
        return master_cdf[var]
    end
    ds = cdfopen(file_paths, start_time, stop_time; open_kw...)
    metadata = master_attributes ? _master_cdf(dataset)[var].attrib : nothing
    return variable(ds, var; metadata)
end

function _split_path(path)
    parts = split(path, '/', limit=2)
    length(parts) == 1 && return String(path), nothing
    dataset, variable = String(parts[1]), String(parts[2])
    @assert !isempty(dataset) "dataset name cannot be empty"
    @assert !isempty(variable) "variable name cannot be empty"
    return dataset, variable
end
