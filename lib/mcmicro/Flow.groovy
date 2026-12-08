package mcmicro

/**
 * Constructs a path to QC directory from the project path
 *
 * @param pathIn path to the project directory
 * @param modName name of the module producing QC (can be '')
 */
static def QC(pathIn, modName) {
    pathIn + "/qc/" + modName
}

/**
 * Determines indices of the start and stop steps in the pipeline
 *
 * @param wfp workflow parameters
 */
static def flowSegment(wfp) {
    // Deprecation checks
    if(wfp['start-at'] == 'probability-maps' ||
        wfp['stop-at'] == 'probability-maps') {
        String msg = "probability-maps is deprecated; please use " +
            "--start-at segmentation and --stop-at segmentation"
        throw new Exception(msg)
    }

    // Valid start/stop steps in the mcmicro pipeline
    List mcsteps = [
        "staging",          // Step 0
        "raw",              // Step 1
        "illumination",     // Step 2
        "registration",     // Step 3
        "background",       // Step 4
        "dearray",          // Step 5
        "segmentation",     // Step 6
        "watershed",        // Step 7
        "quantification",   // Step 8
        "downstream"        // Step 9
        ]

    // Identify starting and stopping indices
    int idxStart = mcsteps.indexOf( wfp['start-at'] )
    int idxStop  = mcsteps.indexOf( wfp['stop-at'] )
    if( idxStart < 0 )
        throw new Exception("Unknown starting step ${wfp['start-at']}")
    if( idxStop < 0 )
        throw new Exception("Unknown stopping step ${wfp['stop-at']}")

    // Advance segmentation -> watershed to ensure no dangling probability maps
    if( idxStop == 6 ) idxStop = 7

    return [idxStart, idxStop]
}

/**
 * Determines which precomputed intermediates are relevant
 *
 * @param wfp workflow parameters
 */
static def precomputed(wfp) {
    // Identify what segment of the pipeline to run
    def (idxStart, idxStop) = flowSegment(wfp)

    // Define whether a precomputed intermediate is relevant
    [
        staging:            idxStart == 0,
        raw:                idxStart <= 3 && idxStart > 0,
        illumination:       idxStart == 3, 
        registration:       idxStart == 4 || (idxStart == 5 && !wfp.background) || (idxStart > 5 && !wfp.tma && !wfp.background), // needed for background (3), tma if no background (4), everything else if both tma and background aren't specified
        background:         idxStart > 4 && wfp.background, // if background specified, required
        dearray:            idxStart > 5 && wfp.tma, // if tma specified, required
        'probability-maps': idxStart == 7,
        segmentation:       idxStart == 8,
        quantification:     idxStart == 9
    ]
}

/**
 * Determines whether to run a given step
 *
 * @param step name of the step in the pipeline
 * @param wfp workflow parameters
 */
static def doirun(step, wfp) {
    // Identify what segment of the pipeline to run
    def (idxStart, idxStop) = flowSegment(wfp)

    switch(step) {
        case 'staging':
            return(idxStart == 0 && idxStop >= 0)
        case 'illumination': 
            return(idxStart <= 2 && idxStop >= 2 && wfp.illumination)
        case 'registration':
            return(idxStart <= 3 && idxStop >= 3)
        case 'background':
            return(idxStart <= 4 && idxStop >= 4 && wfp.background)
        case 'dearray':
            return(idxStart <= 5 && idxStop >= 5 && wfp.tma)
        case 'segmentation':
            return(idxStart <= 6 && idxStop >= 6)
        case 'watershed':
            return(idxStart <= 7 && idxStop >= 7)
        case 'quantification':
            return(idxStart <= 8 && idxStop >= 8)
        case 'downstream':
            return(idxStart <= 9 && idxStop >= 9)
        case 'viz':
            return(wfp.viz)
        default:
            throw new Exception("Unknown step name ${step}")
    }
}

/**
 * Gates a process input channel on whether a step should run.
 * Passing an empty channel to a process keeps it from running and leaves
 * its outputs empty, which replaces `when: doirun(...)` in the processes.
 *
 * @param step name of the step in the pipeline
 * @param wfp workflow parameters
 * @param ch the input channel of the process
 */
static def gate(step, wfp, ch) {
    doirun(step, wfp) ? ch : nextflow.Channel.empty()
}

/**
 * Publishing modes that qc-files can take after `inherit` is resolved.
 * Processes that publish QC files have one publishDir per mode, because
 * `mode:` cannot depend on process inputs (see qcSaveAs()).
 */
static List qcModes() {
    ['copy', 'move', 'link', 'symlink', 'rellink', 'copyNoFollow']
}

/**
 * saveAs logic for the per-mode QC publishDir directives: returns the
 * (renamed) file name if qc-files is set to the directive's mode, and null
 * (do not publish) otherwise.
 *
 * @param mode publishing mode of the publishDir directive
 * @param wfp workflow parameters
 * @param fn the name to publish the file under
 */
static def qcSaveAs(mode, wfp, fn) {
    wfp['qc-files'] == mode ? fn : null
}

/**
 * Tests a file name against a glob, with the same semantics as the
 * `pattern:` option of publishDir. Used in saveAs closures in place of a
 * `pattern:` that depends on process inputs.
 *
 * @param pattern glob pattern, e.g. '*.{tif,tiff}'
 * @param fn file name relative to the task directory
 */
static boolean globMatch(pattern, fn) {
    java.nio.file.FileSystems.getDefault()
        .getPathMatcher("glob:" + pattern)
        .matches(java.nio.file.Paths.get(fn.toString()))
}
