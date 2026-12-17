const RecordedDatasetKind = NamedTuple{
    (:quantity_kind, :unit_system, :natural_units),
    Tuple{String, IS.AbstractUnitSystem, String},
}

"""
Output entries the tables can carry, with the quantity kind and units of the values
recorded for each: the solved voltage of each bus. The tables have no branch flow
columns, so no flow entries exist.
"""
const RECORDED_DATASETS = Dict{String, RecordedDatasetKind}(
    "PowerFlowVoltageMagnitude" => (
        quantity_kind = "Voltage", unit_system = IS.CU, natural_units = ""),
    "PowerFlowVoltageAngle" => (
        quantity_kind = "Angle", unit_system = IS.NU, natural_units = "rad"),
)

"""
The values of one output entry for one component type, in the order the builders
recorded them, with the document id and name of each component.
"""
struct RecordedDataset
    ids::Vector{Int}
    names::Vector{String}
    values::Vector{Float64}
end

"""
The solved bus state the tables carry, recorded by the builders while they
build the input document. Keyed by `(entry_type, component_type)`.
"""
struct RecordedOutputs
    source_type::String
    datasets::Dict{Tuple{String, String}, RecordedDataset}
end

function RecordedOutputs(source_type::AbstractString)
    return RecordedOutputs(
        String(source_type),
        Dict{Tuple{String, String}, RecordedDataset}(),
    )
end

get_source_type(rec::RecordedOutputs) = rec.source_type
get_datasets(rec::RecordedOutputs) = rec.datasets

"""
Record `value` of `entry_type` for the component `id` named `name`. Throws an
`ArgumentError` when `entry_type` is not in [`RECORDED_DATASETS`](@ref).
"""
function record_output!(
    rec::RecordedOutputs,
    entry_type::AbstractString,
    component_type::AbstractString,
    id::Int,
    name::AbstractString,
    value::Real,
)
    if !haskey(RECORDED_DATASETS, entry_type)
        throw(
            ArgumentError(
                "\"$entry_type\" is not a recorded output entry; expected one of " *
                join(sort!(collect(keys(RECORDED_DATASETS))), ", "),
            ),
        )
    end
    dataset = get!(get_datasets(rec), (String(entry_type), String(component_type))) do
        RecordedDataset(Int[], String[], Float64[])
    end
    push!(dataset.ids, id)
    push!(dataset.names, String(name))
    push!(dataset.values, Float64(value))
    return
end

const OUTPUTS_MODEL_NAME = "model"
"""
The name of the dataset holding `entry` for the components of `type`:
`"<entry>__<type>"`. PowerFlows names its datasets the same way.
"""
_dataset_name(entry::AbstractString, type::AbstractString) = "$(entry)__$(type)"
const SYSTEM_DOCUMENT_FILE = "system.json"

"""
Write the input document of `sys` as the system bundle of an outputs artifact, in the file
name PowerSystems reads a bundle from.
"""
function IS.write_system_bundle(sys::OpenAPISystem, dir::AbstractString)
    to_json(sys, joinpath(dir, SYSTEM_DOCUMENT_FILE))
    return
end

"""
Throw an `ArgumentError` unless every recorded entry has exactly one value for each
component of its type in the document, and all entries of one component type list their
components in the same order: one component axis serves them all.
"""
function _check_coverage(sys::OpenAPISystem, rec::RecordedOutputs)
    order_by_type = Dict{String, Vector{Int}}()
    for ((entry, type), dataset) in sort!(collect(get_datasets(rec)); by = first)
        names = Dict{Int, String}(
            get_value(c, :id) => get_value(c, :name) for c in get_components(sys, type)
        )
        seen = Set{Int}()
        for id in dataset.ids
            if !haskey(names, id)
                throw(
                    ArgumentError(
                        "$entry on $type has a value for id $id, which is no $type " *
                        "in the document",
                    ),
                )
            end
            if id in seen
                throw(
                    ArgumentError(
                        "$entry on $type has more than one value for $type " *
                        "\"$(names[id])\" (id $id)",
                    ),
                )
            end
            push!(seen, id)
        end
        for id in sort!(collect(keys(names)))
            if !(id in seen)
                throw(
                    ArgumentError(
                        "$entry on $type has no value for $type \"$(names[id])\" (id $id)",
                    ),
                )
            end
        end
        if get!(order_by_type, type, dataset.ids) != dataset.ids
            throw(
                ArgumentError(
                    "$entry on $type lists its components in a different order than " *
                    "the other entries on $type",
                ),
            )
        end
    end
    return
end

"""
Write the operating point recorded in `rec` as an outputs artifact in `dir`, with the
input document of `sys` as its system bundle. One `power_flow` model holds one time step
of each recorded entry. Throws an `ArgumentError`, before writing anything, when an entry
does not cover every component of its type, or when `dir` already holds an artifact.
"""
function _write_artifact(dir::AbstractString, sys::OpenAPISystem, rec::RecordedOutputs)
    _check_coverage(sys, rec)
    datasets = get_datasets(rec)
    keys_by_type = sort!(collect(keys(datasets)); by = key -> (key[2], key[1]))

    time_axis = IS.LabelAxis("time_step", ["1"])
    axes = IS.OutputAxis[time_axis]
    component_axes = Dict{String, IS.ComponentAxis}()
    axis_data = Dict{Tuple{String, String}, IS.AxisData}()
    for type in sort!(unique!([type for (_, type) in keys_by_type]))
        entry = minimum(e for (e, t) in keys_by_type if t == type)
        dataset = datasets[(entry, type)]
        axis = IS.ComponentAxis([IS.ComponentAxisColumn(type)], length(dataset.ids))
        component_axes[type] = axis
        push!(axes, axis)
        axis_data[(OUTPUTS_MODEL_NAME, IS.axis_name(axis))] = IS.AxisData(
            reshape(Int64.(dataset.ids), 1, :),
            reshape(dataset.names, 1, :),
        )
    end

    descriptors = IS.OutputDataset[]
    values = Dict{Tuple{String, String}, Matrix{Float64}}()
    for (entry, type) in keys_by_type
        kind = RECORDED_DATASETS[entry]
        name = _dataset_name(entry, type)
        push!(
            descriptors,
            IS.dataset_descriptor(
                name, entry,
                IS.OutputAxis[time_axis, component_axes[type]];
                quantity_kind = kind.quantity_kind,
                unit_system = kind.unit_system,
                natural_units = kind.natural_units,
            ),
        )
        values[(OUTPUTS_MODEL_NAME, name)] =
            reshape(datasets[(entry, type)].values, :, 1)
    end

    uuid = string(UUIDs.uuid4())
    model = IS.OutputsModel(;
        name = OUTPUTS_MODEL_NAME,
        model_type = "power_flow",
        source_data_uuid = uuid,
        supports_realized_values_post_calculation = false,
        settings = Dict{String, Any}(
            "base_power" => get_base_power(sys),
            "network_resolution" => "nodal",
            "time_step_count" => 1,
            "source_type" => get_source_type(rec),
        ),
        axes = axes,
        datasets = descriptors,
    )
    producer = IS.ProducerInfo(
        "PowerTableDataParser",
        string(pkgversion(@__MODULE__)),
        "julia $(VERSION)",
    )
    doc = IS.OutputsDocument(
        "power_flow",
        producer,
        Dict(uuid => IS.system_bundle_dirname(uuid)),
        [model],
    )
    IS.write_outputs(
        dir,
        doc;
        axis_data = axis_data,
        values = values,
        tables = Dict{Tuple{String, String}, NamedTuple}(),
        systems = Dict(uuid => sys),
    )
    return
end
