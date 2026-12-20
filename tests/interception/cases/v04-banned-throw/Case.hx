// expect: V04 BannedThrow
import boring.VectorError;
import boring.VectorException;

class Case {
    static function main():Void {
        throw new VectorException(VectorError.BadMagic);
    }
}
