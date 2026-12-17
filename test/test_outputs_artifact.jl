_data() = PDP.PowerSystemTableData(RTS_GMLC_DIR, 100.0, DESCRIPTORS)
_dataset(rec, entry, type) = PDP.get_datasets(rec)[(entry, type)]
_by_id(ds) = Dict(zip(ds.ids, ds.values))
_doc_ids(sys, type) = Set(PDP.get_value(c, :id) for c in PDP.get_components(sys, type))

@testset "Recording: RTS buses" begin
    (sys, rec) = PDP._build_power_flow_tables(_data())
    @test PDP.get_source_type(rec) == "tables"
    @test Set(keys(PDP.get_datasets(rec))) ==
          Set([("PowerFlowVoltageMagnitude", "ACBus"), ("PowerFlowVoltageAngle", "ACBus")])
    for entry in ("PowerFlowVoltageMagnitude", "PowerFlowVoltageAngle")
        @test Set(_dataset(rec, entry, "ACBus").ids) == _doc_ids(sys, "ACBus")
    end
    abel = first(
        b for b in PDP.get_components(sys, "ACBus") if PDP.get_value(b, :name) == "Abel"
    )
    abel_id = PDP.get_value(abel, :id)
    @test _by_id(_dataset(rec, "PowerFlowVoltageMagnitude", "ACBus"))[abel_id] ≈ 1.04777
    @test _by_id(_dataset(rec, "PowerFlowVoltageAngle", "ACBus"))[abel_id] ≈
          deg2rad(-7.74152)
    # The PQ bus has a recorded voltage and no setpoint in the document.
    adler = first(
        b for b in PDP.get_components(sys, "ACBus") if PDP.get_value(b, :name) == "Adler"
    )
    @test _by_id(_dataset(rec, "PowerFlowVoltageMagnitude", "ACBus"))[PDP.get_value(
        adler,
        :id,
    )] ≈ 1.01085
    @test PDP.is_absent(PDP.get_value(adler, :voltage_setpoint))
end

@testset "Recording: power_units does not change the recorded values" begin
    (_, natural) = PDP._build_power_flow_tables(_data())
    (_, component) = PDP._build_power_flow_tables(_data(); power_units = "COMPONENT_BASE")
    @test keys(PDP.get_datasets(natural)) == keys(PDP.get_datasets(component))
    for (key, ds) in PDP.get_datasets(natural)
        other = _dataset(component, key...)
        @test (ds.ids, ds.names, ds.values) == (other.ids, other.names, other.values)
    end
end

@testset "Recording: build_openapi_system builds the same document" begin
    # The document names its time series sidecar after itself, so both sit under one name.
    function written(system)
        return mktempdir() do dir
            file = joinpath(dir, "system.json")
            PDP.to_json(system, file)
            return read(file, String)
        end
    end
    @test written(PDP.build_openapi_system(_data())) ==
          written(first(PDP._build_power_flow_tables(_data())))
end

@testset "Recording: an unknown entry type throws" begin
    rec = PDP.RecordedOutputs("tables")
    @test_throws r"NotADataset" PDP.record_output!(
        rec,
        "NotADataset",
        "ACBus",
        1,
        "b1",
        1.0,
    )
end

_reader(dir) =
    IS.open_outputs_reader(dir; check = PowerOutputSchemas.check_power_convention)
_read(reader, entry, type) =
    IS.read_dataset(Float64, reader, "model", PDP._dataset_name(entry, type))[1]
_axis(reader, type) = IS.read_axis_data(reader, "model", type)

@testset "Artifact: RTS tables" begin
    dir = joinpath(mktempdir(), "nested", "case")
    system = PDP.write_power_flow_tables(dir, _data())
    (_, rec) = PDP._build_power_flow_tables(_data())
    reader = _reader(dir)
    doc = IS.get_document(reader)
    model = only(IS.get_models(doc))
    @test IS.get_model_type(model) == "power_flow"
    @test IS.get_settings(model) == Dict{String, Any}(
        "base_power" => 100.0,
        "network_resolution" => "nodal",
        "time_step_count" => 1,
        "source_type" => "tables",
    )
    uuid = IS.get_source_data_uuid(model)
    @test IS.get_systems(doc) == Dict(uuid => "system-$(uuid)")
    bundle_json = joinpath(dir, "system-$(uuid)", "system.json")
    expected_json = joinpath(mktempdir(), "system.json")
    PDP.to_json(system, expected_json)
    @test read(bundle_json, String) == read(expected_json, String)
    @test length(IS.list_datasets(reader, "model")) == 2
    for ((entry, type), ds) in PDP.get_datasets(rec)
        axis = _axis(reader, type)
        @test vec(IS.get_ids(axis)) == ds.ids
        @test vec(IS.get_labels(axis)) == ds.names
        @test _read(reader, entry, type) == reshape(ds.values, :, 1)
    end
    @test Set(vec(IS.get_ids(_axis(reader, "ACBus")))) == _doc_ids(system, "ACBus")
end

@testset "Artifact: a partially recorded component type throws before writing" begin
    (sys, full) = PDP._build_power_flow_tables(_data())
    partial = PDP.RecordedOutputs("tables")
    ds = PDP.get_datasets(full)[("PowerFlowVoltageAngle", "ACBus")]
    for i in 2:length(ds.ids)
        PDP.record_output!(
            partial, "PowerFlowVoltageAngle", "ACBus", ds.ids[i], ds.names[i], ds.values[i],
        )
    end
    dir = mktempdir()
    message = "PowerFlowVoltageAngle on ACBus has no value for ACBus \"$(ds.names[1])\""
    @test_throws Regex(message) PDP._write_artifact(dir, sys, partial)
    @test !isfile(joinpath(dir, "outputs.json"))
end

@testset "Artifact: an existing artifact is not overwritten" begin
    dir = mktempdir()
    PDP.write_power_flow_tables(dir, _data())
    before = read(joinpath(dir, "outputs.json"), String)
    @test_throws ArgumentError PDP.write_power_flow_tables(dir, _data())
    @test read(joinpath(dir, "outputs.json"), String) == before
end
