package android.util

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING

/** Android's AtomicFile: a write replaces the file only once it is finished. Descriptors follow API 35. */
open class AtomicFile(private val baseName: File) {
    private val newName = File(baseName.path + ".new")

    open fun getBaseFile(): File = baseName
    open fun delete() { baseName.delete(); newName.delete() }

    open fun startWrite(): FileOutputStream {
        baseName.absoluteFile.parentFile?.mkdirs()
        return FileOutputStream(newName)
    }
    open fun finishWrite(str: FileOutputStream?) {
        if (str == null) return
        str.fd.sync()
        str.close()
        Files.move(newName.toPath(), baseName.toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
    }
    open fun failWrite(str: FileOutputStream?) {
        if (str == null) return
        str.close()
        newName.delete()
    }

    open fun openRead(): FileInputStream = FileInputStream(baseName)
    open fun readFully(): ByteArray = openRead().use { it.readBytes() }
    open fun exists(): Boolean = baseName.exists()
}
