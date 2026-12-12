def escapeForImagej(s) {
    // When passing an arbitrary string as an ImageJ macro parameter value, we
    // must backslash-escape backslashes and double-quotes and wrap the whole
    // thing with double-quotes.
    "\"" + s.toString().replace("\\", "\\\\").replace("\"", "\\\"") + "\""
}

process illumination {
    container "${params.contPfx}${module.container}:${module.version}"

    // Output profiles
    publishDir path: { "${params.in}/illumination/${sname}" }, mode: "${params.publish_dir_mode}",
      pattern: '*.tif'

    // Provenance
    publishDir "${mcmicro.Flow.QC(params.in, 'provenance')}", mode: 'copy', 
      pattern: '.command.{sh,log}',
      saveAs: {fn -> fn.replace('.command', "${module.name}-${task.index}")}
    
    input:
      val wfp
      val module
      tuple val(sname), path(raw), val(relPath) // raw is only for staging, use relPath for paths
    output:
      tuple val(sname), path('*-dfp.tif'), emit: dfp
      tuple val(sname), path('*-ffp.tif'), emit: ffp
      tuple path('.command.sh'), path('.command.log')

    script:
    def relP = java.nio.file.Paths.get(relPath)
    def fn = escapeForImagej(relP)
    def xpn = escapeForImagej(relP.subpath(0, 1))
    def macroParams = mcmicro.Util.escapeForShell(
        """filename=$fn,output_dir=".",experiment_name=$xpn"""
    )
    """
    /opt/fiji/Fiji.app/ImageJ-linux64 --ij2 --headless \
      --run /opt/fiji/imagej_basic_ashlar.py \
      $macroParams
    """
}
