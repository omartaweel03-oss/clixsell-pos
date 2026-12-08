package com.clixsell.updater;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import org.junit.jupiter.api.Test;

class InstallRegistryTest {

    @Test
    void opensTheKeyWithOnlySetValueAndQueryValues() throws IOException {
        String s = InstallRegistry.Reg.script(new String[][]{{"Version", "String", "1.0.1"}, {"Build", "DWord", "2"}});
        assertTrue(s.contains("OpenSubKey('SOFTWARE\\ClixSell'"));
        assertTrue(s.contains("RegistryRights]'SetValue, QueryValues'"));
        assertTrue(s.contains("$k.SetValue('Version','1.0.1',[Microsoft.Win32.RegistryValueKind]::String);"));
        assertTrue(s.contains("$k.SetValue('Build',[int]2,[Microsoft.Win32.RegistryValueKind]::DWord);"));
        assertFalse(s.contains("CreateSubKey"));
    }

    @Test
    void rejectsValuesThatCouldInjectCode() {
        assertThrows(IOException.class, () -> InstallRegistry.Reg.script(new String[][]{{"Version", "String", "1');Remove-Item x;('"}}));
        assertThrows(IOException.class, () -> InstallRegistry.Reg.script(new String[][]{{"Ver;sion", "String", "1"}}));
        assertThrows(IOException.class, () -> InstallRegistry.Reg.script(new String[][]{{"Build", "DWord", "1.5"}}));
    }
}
