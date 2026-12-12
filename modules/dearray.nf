process coreograph {
    container "${params.contPfx}${module.container}:${module.version}"
    
    // Output
    publishDir "${params.in}/dearray", mode: "${params.publish_dir_mode}",
      pattern: '{*.ome.tif,**mask.tif}'

    // QC: one publishDir per mode, since mode: cannot depend on mcp (see mcmicro.Flow.qcSaveAs)
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'copy',
      pattern: '{TMA_MAP.tif,centroidsY-X.txt}', saveAs: {fn -> mcmicro.Flow.qcSaveAs('copy', mcp.workflow, fn)}
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'move',
      pattern: '{TMA_MAP.tif,centroidsY-X.txt}', saveAs: {fn -> mcmicro.Flow.qcSaveAs('move', mcp.workflow, fn)}
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'link',
      pattern: '{TMA_MAP.tif,centroidsY-X.txt}', saveAs: {fn -> mcmicro.Flow.qcSaveAs('link', mcp.workflow, fn)}
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'symlink',
      pattern: '{TMA_MAP.tif,centroidsY-X.txt}', saveAs: {fn -> mcmicro.Flow.qcSaveAs('symlink', mcp.workflow, fn)}
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'rellink',
      pattern: '{TMA_MAP.tif,centroidsY-X.txt}', saveAs: {fn -> mcmicro.Flow.qcSaveAs('rellink', mcp.workflow, fn)}
    publishDir path: { mcmicro.Flow.QC(params.in, module.name) }, mode: 'copyNoFollow',
      pattern: '{TMA_MAP.tif,centroidsY-X.txt}', saveAs: {fn -> mcmicro.Flow.qcSaveAs('copyNoFollow', mcp.workflow, fn)}
    
    // Provenance
   publishDir "${mcmicro.Flow.QC(params.in, 'provenance')}", mode: 'copy', 
      pattern: '.command.{sh,log}',
      saveAs: {fn -> fn.replace('.command', "${module.name}")}
    
    input:
      val mcp
      val module
      path s
    
    output:
      path "*.ome.tif", emit: cores
      path "**_mask.tif", emit: masks
      path "TMA_MAP.tif"
      path "centroidsY-X.txt"
      tuple path('.command.sh'), path('.command.log')    

    script:
    """
    ${module.cmd} ${module.input} $s ${mcmicro.Opts.moduleOpts(module, mcp)}
    """
}

workflow dearray {
  take:
    mcp     // MCMICRO parameters (as returned by Opts.parseParams())
    tma     // Image of the entire TMA

  main:
    coreograph(mcp, mcp.modules['dearray'], mcmicro.Flow.gate('dearray', mcp.workflow, tma))

  emit:
    cores = coreograph.out.cores.flatten()
    masks = coreograph.out.masks.flatten()
}
