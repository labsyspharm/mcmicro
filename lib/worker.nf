// General worker process
//
// Inputs:
//   tag     - used to match against other files at the pipeline level
//             the tag is assigned to the outputs without being modified by the worker
//   module  - a list of module parameters (usually comes from config/modules.config)
//     .name      - name of the module
//     .container - associated Docker container image
//     .version   - Docker container image tag
//     .cmd       - command to be executed inside the container
//     .input     - how the input will be provided to the module
//     .model     - (optional) how a custom model will be provided to the module
//   model   - a custom model file that a user specifies through --${module.name}-model
//   inp     - input file to process (e.g., .ome.tif for probability-map generation)
//   fnOut   - (optional) if not '', outputs will be renamed to this upon publication
//   outfmt  - a glob pattern defining the outputs to capture
//   pubDir  - directory to publish outputs to
//
// The worker always runs on the inputs it receives. Callers decide whether
//   their step should run, by passing an empty channel otherwise
//   (see mcmicro.Flow.gate()).
//
// Outputs:
//   The process captures files matching outfmt and publishes them to pubDir
//   It also captures and publishes all files in the plots/ subdirectory
//   Lastly, it captures all files in the qc/ subdirectory and publishes them to project/qc/
process worker {
    container "${params.contPfx}${module.container}:${module.version}"
    tag "${module.name}-${task.index}"
    
    // publishDir may refer to process inputs only inside closures:
    //   use a closure for path:, and filter with saveAs instead of a dynamic pattern:

    // Output files in the pre-configured output format (outfmt) and optional plots
    publishDir path: { pubDir }, mode: "${params.publish_dir_mode}",
      saveAs: { fn -> mcmicro.Flow.globMatch(outfmt, fn) ? (fnOut != '' ? fnOut : fn) : null }
    publishDir path: { pubDir }, mode: "${params.publish_dir_mode}", pattern: 'plots/**'

    // QC: one publishDir per mode, since mode: cannot depend on mcp (see mcmicro.Flow.qcSaveAs)
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'copy', pattern: 'qc/**',
      saveAs: { fn -> mcmicro.Flow.qcSaveAs('copy', mcp.workflow, fn.replaceFirst("qc/","")) }
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'move', pattern: 'qc/**',
      saveAs: { fn -> mcmicro.Flow.qcSaveAs('move', mcp.workflow, fn.replaceFirst("qc/","")) }
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'link', pattern: 'qc/**',
      saveAs: { fn -> mcmicro.Flow.qcSaveAs('link', mcp.workflow, fn.replaceFirst("qc/","")) }
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'symlink', pattern: 'qc/**',
      saveAs: { fn -> mcmicro.Flow.qcSaveAs('symlink', mcp.workflow, fn.replaceFirst("qc/","")) }
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'rellink', pattern: 'qc/**',
      saveAs: { fn -> mcmicro.Flow.qcSaveAs('rellink', mcp.workflow, fn.replaceFirst("qc/","")) }
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'copyNoFollow', pattern: 'qc/**',
      saveAs: { fn -> mcmicro.Flow.qcSaveAs('copyNoFollow', mcp.workflow, fn.replaceFirst("qc/","")) }
    
    // Provenance
    publishDir "${mcmicro.Flow.QC(params.in, 'provenance')}", mode: 'copy', 
      pattern: '.command.{sh,log}',
      saveAs: {fn -> fn.replace('.command', "${module.name}-${task.index}")}

    input:
        val(mcp)
        tuple val(tag), val(module), file(model), path(inp), val(pubDir), val(fnOut)
        val(outfmt)

    output:

    // Every worker emits a tuple (tag, module used, result)
    // The tag is used to match against files in other pipeline steps
    tuple val(tag), val("${module.name}"), path("$outfmt"), emit: res

    // Modules have the option of producing additional files in plots/ and qc/
    //   subdirectories. These are captured and published to the project directory.
    path('plots/**'), optional: true
    path('qc/**'), optional: true

    // Provenance
    tuple path('.command.sh'), path('.command.log')

    // We are creating a copy of the model file to deal with some tools locking files
    // Without this copying, the lock prevents parallel execution of multiple processes
    //   if they all use the same model file.
    script:

    // Find module specific parameters
    def opts = "${mcmicro.Opts.moduleOpts(module, mcp)}"

    // Determine if we need to pass the input as a membrane image also
    def mmbr = (opts.indexOf('membrane') > -1 && module.containsKey('membrane-input')) ?
      "${module['membrane-input']} $inp" : ""

    // Compose the command
    def cmd = "${module.cmd} ${module.input} $inp $mmbr $opts"
    String m = "${module.name}-model"

    // Create a copy of the model file if one is provided
    if( mcp.workflow.containsKey(m) ) {
      def mdlcp = "cp-${model.name}"
      """
      cp $model $mdlcp
      $cmd ${module.model} $mdlcp    
      """
    } else {
      """
      $cmd
      """
    }
}
