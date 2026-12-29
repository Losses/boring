package driver;

typedef SourceSet = {
    name:String,
    packages:Array<String>,
    types:Array<String>,
    discover:Array<Discovery>,
    ?extendsSets:Array<String>,
    ?excludeTypes:Array<String>
};
