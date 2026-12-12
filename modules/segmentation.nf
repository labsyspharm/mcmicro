process s3seg {
    container "${params.contPfx}${module.container}:${module.version}"

    // Output
    publishDir path: { "${pubDir}/${tag}" }, mode: "${params.publish_dir_mode}",
      pattern: '{*/*.ome.tif,*.csv}', saveAs: {f -> file(f).name}

    // QC: one publishDir per mode, since mode: cannot depend on mcp (see mcmicro.Flow.qcSaveAs)
    publishDir path: { mcmicro.Flow.QC(params.in, '/s3seg/' + tag) }, mode: 'copy',
      pattern: '*/qc/**', saveAs: {f -> mcmicro.Flow.qcSaveAs('copy', mcp.workflow, file(f).name)}
    publishDir path: { mcmicro.Flow.QC(params.in, '/s3seg/' + tag) }, mode: 'move',
      pattern: '*/qc/**', saveAs: {f -> mcmicro.Flow.qcSaveAs('move', mcp.workflow, file(f).name)}
    publishDir path: { mcmicro.Flow.QC(params.in, '/s3seg/' + tag) }, mode: 'link',
      pattern: '*/qc/**', saveAs: {f -> mcmicro.Flow.qcSaveAs('link', mcp.workflow, file(f).name)}
    publishDir path: { mcmicro.Flow.QC(params.in, '/s3seg/' + tag) }, mode: 'symlink',
      pattern: '*/qc/**', saveAs: {f -> mcmicro.Flow.qcSaveAs('symlink', mcp.workflow, file(f).name)}
    publishDir path: { mcmicro.Flow.QC(params.in, '/s3seg/' + tag) }, mode: 'rellink',
      pattern: '*/qc/**', saveAs: {f -> mcmicro.Flow.qcSaveAs('rellink', mcp.workflow, file(f).name)}
    publishDir path: { mcmicro.Flow.QC(params.in, '/s3seg/' + tag) }, mode: 'copyNoFollow',
      pattern: '*/qc/**', saveAs: {f -> mcmicro.Flow.qcSaveAs('copyNoFollow', mcp.workflow, file(f).name)}

    // Provenance
    publishDir "${mcmicro.Flow.QC(params.in, 'provenance')}", mode: 'copy',
      pattern: '.command.{sh,log}',
      saveAs: {fn -> fn.replace('.command', "${module.name}-${task.index}")}
    
    input:
      val mcp
      val module
      tuple val(tag), path(core), file('mask.tif'), path(probs), val(bypass)
      val pubDir

    output:
      // output for quantification
      tuple val(tag), path("*/*.ome.tif"), emit: segmasks
      tuple val(tag), path("*.csv"), emit: puncta, optional: true

      // qc and provenance
      path('*/qc/**'), optional: true
      tuple path('.command.sh'), path('.command.log')

    script:
    def crop = mcp.workflow['tma'] ?
    '--crop dearray --maskPath mask.tif' :
    ''
    """
    python /app/S3segmenter.py $crop \
       --imagePath $core --stackProbPath $probs \
       $bypass ${mcmicro.Opts.moduleOpts(module, mcp)} --outputPath .
    """
}

include {worker} from '../lib/worker'
include {roadie} from '../roadie.nf'

workflow segmentation {
  take:
    mcp         // MCMICRO parameters (as returned by Opts.parseParams())
    imgs        // Input images
    tmamasks    // TMA masks (if any)
    prepmaps    // Pre-computed probability maps

  main:
    // A channel iterating over the segmentation modules
    moduleSeg = channel.of( mcp.modules['segmentation'] ).flatten()

    // Define relevant paths
    pathPM  = "${params.in}/probability-maps"
    pathSeg = "${params.in}/segmentation"

    // Compose a mapping for which modules need watershed
    needWS  = moduleSeg.map{ it -> tuple(it.watershed, it.name) }

    // Cut out the segmentation channels if requested
    recyzeIn = imgs.branch{
      toCut: mcp.workflow['segmentation-recyze']
      noCut: !mcp.workflow['segmentation-recyze']
    }

    // Account for 0-based indexing in recyze
    chan = mcp.workflow.containsKey('segmentation-channel') ?
      mcp.workflow['segmentation-channel'].toString()
        .tokenize().collect{ c -> "${(c as int)-1}"}.join(' ') : '0'

    nuc_chan = mcp.workflow.containsKey('segmentation-nuclear-channel') ?
      mcp.workflow['segmentation-nuclear-channel'].toString()
        .tokenize().collect{ c -> "${(c as int)-1}"}.join(' ') : '0'

    mem_chan = mcp.workflow.containsKey('segmentation-membrane-channel') ?
      mcp.workflow['segmentation-membrane-channel'].toString()
        .tokenize().collect{ c -> "${(c as int)-1}"}.join(' ') : ''

    recyzeOut = roadie('recyze', 
      recyzeIn.toCut,
      ["--channels $chan",
        mcp.workflow.containsKey('segmentation-nuclear-channel')  ? "--nuclear_channels $nuc_chan"  : "",
        mcp.workflow.containsKey('segmentation-membrane-channel') ? "--membrane_channels $mem_chan" : "",
        mcp.workflow['segmentation-max-projection']               ? "--max_projection"              : ""].join(" ").trim(), 
      false, '' )

    // Determine IDs of images
    id_cut   = recyzeOut.map{ f -> tuple(mcmicro.Util.getFileID(f, '_crop.ome'), f) }
    id_uncut = recyzeIn.noCut.map{ f -> tuple(mcmicro.Util.getImageID(f), f) }
    id_imgs = id_cut.mix(id_uncut)

    // Determine if there are any custom models for each module
    // Overwrite output filenames with <image>-pmap.tif for pmap generators
    // Publish instance segmentation outputs directly to segmentation/
    inpPM = moduleSeg.map{ it -> String m = "${it.name}-model";
		         tuple(it, mcp.workflow.containsKey(m) ?
		               file(mcp.workflow[m]) : 'built-in') }
        .combine(id_imgs)
        .map{ mod, _2, tag, f -> 
             mod.watershed == 'no' ?
             tuple(tag, mod, _2, f, "${pathSeg}/${mod.name}-${tag}", '') :
             tuple(tag, mod, _2, f, "${pathPM}/${mod.name}", tag + '-pmap.tif') }

    // Run probability map generators and instance segmenters
    // All outputs will be published to probability-maps/
    worker( mcp, mcmicro.Flow.gate('segmentation', mcp.workflow, inpPM), '*.{tif,tiff}' )

    // Merge against precomputed probability maps
    //  and information about whether the module needs watershed
    allpmaps = prepmaps.map{ mtd, f ->
        tuple(mcmicro.Util.getFileID(f, '-pmap'), mtd, f) }
        .mix(worker.out.res)
        .combine( needWS, by:1 )   // changes order to (mtd, tag, f, ws)
    
    // Filter out any workers who published their files to segmentation/
    //   i.e., all the instance segmenters
    // Add nuclear segmentation bypass to those that require it
    id_pmaps = allpmaps.filter{ _1, _2, _3, ws -> ws != 'no' }
        .map{ mtd, tag, _3, ws -> ws == 'bypass' ?
             tuple(tag, mtd, _3, '--nucleiRegion bypass') :
             tuple(tag, mtd, _3, '') }

    // Determine IDs of TMA masks
    // Whole-slide images have no TMA masks
    id_wsi = id_imgs.map{ id, _2 -> tuple(id, 'NO_MASK') }
        .filter{ !mcp.workflow['tma'] }
    id_masks = tmamasks.map{ f -> tuple(mcmicro.Util.getFileID(f,'_mask'), f) }
        .mix(id_wsi)

    // Combine everything based on IDs
    inputs = id_imgs.join(id_masks).combine( id_pmaps, by:0 )
    	.map{ tag, img, msk, mtd, pm, bypass ->
	        tuple("${mtd}-${tag}", img, msk, pm, bypass) }

    // Apply s3seg to probability-maps only
    s3seg( mcp, mcp.modules['watershed'],
      mcmicro.Flow.gate('watershed', mcp.workflow, inputs), pathSeg )

    // Merge against instance segmentation outputs
    instSeg = allpmaps.filter{ _1, _2, _3, ws -> ws == 'no' }
        .map{ mtd, tag, _3, _4 -> tuple("${mtd}-${tag}", _3) }.groupTuple()
        .map{ mt, paths -> tuple(mt, paths.flatten()) }
    
  emit:
    s3seg.out.segmasks.mix(instSeg)
}
